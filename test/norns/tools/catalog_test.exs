defmodule Norns.Tools.CatalogTest do
  use Norns.DataCase, async: false

  alias Norns.Subagents.ToolPolicy
  alias Norns.Tools.Catalog
  alias Norns.Tools.Tool
  alias Norns.Workers.WorkerRegistry

  # Unique account ids per test keep the shared registry from cross-talking.
  defp account_id, do: System.unique_integer([:positive]) + 200_000

  defp tool_def(name), do: %{"name" => name, "description" => name, "input_schema" => %{}}
  defp tool(name), do: %Tool{name: name, description: name, input_schema: %{}}
  defp names(tools), do: Enum.map(tools, & &1.name)

  test "built-ins are always there and a worker cannot displace one" do
    tid = account_id()
    :ok = WorkerRegistry.register_worker(tid, "w", self(), [tool_def("ask_human"), tool_def("search")])

    tools = Catalog.for_account(tid)

    assert "search" in names(tools)
    # One entry per name, and the surviving ask_human is the orchestrator's.
    assert Enum.count(tools, &(&1.name == "ask_human")) == 1
    assert Enum.find(tools, &(&1.name == "ask_human")).source == :builtin

    WorkerRegistry.unregister_worker(tid, "w")
  end

  test "gard-filtered, because a list is a promise that dispatch can reach the tool" do
    tid = account_id()
    :ok = WorkerRegistry.register_worker(tid, "plain", self(), [tool_def("plain_tool")])
    :ok = WorkerRegistry.register_worker(tid, "garded", self(), [tool_def("gard_tool")], gard: 7)
    :ok = WorkerRegistry.register_worker(tid, "other", self(), [tool_def("other_tool")], gard: 8)

    # A no-gard run reaches no gard's tools.
    assert "plain_tool" in names(Catalog.for_account(tid))
    refute "gard_tool" in names(Catalog.for_account(tid))

    # A gard-bound run reaches its gard's tools and the no-gard workers'
    # (the account-wide services), never another gard's.
    in_gard = Catalog.for_account(tid, gard: 7)
    assert %{gard: 7} = Enum.find(in_gard, &(&1.name == "gard_tool"))
    assert %{gard: nil} = Enum.find(in_gard, &(&1.name == "plain_tool"))
    refute "other_tool" in names(in_gard)

    WorkerRegistry.unregister_worker(tid, "plain")
    WorkerRegistry.unregister_worker(tid, "garded")
    WorkerRegistry.unregister_worker(tid, "other")
  end

  test "the policy filters the agent's own and the worker's tools, never the built-ins" do
    tid = account_id()
    :ok = WorkerRegistry.register_worker(tid, "w", self(), [tool_def("allowed"), tool_def("denied")])
    policy = %ToolPolicy{mode: :allowlist, allowed_tools: ["allowed", "mine"]}

    tools = Catalog.for_account(tid, policy: policy, extra: [tool("mine"), tool("not_mine")])
    names = names(tools)

    assert "allowed" in names
    assert "mine" in names
    refute "denied" in names
    refute "not_mine" in names

    # Built-ins are orchestrator semantics, not part of what a policy selects.
    assert "ask_human" in names
    assert "wait" in names

    WorkerRegistry.unregister_worker(tid, "w")
  end

  test "builtins withholds built-ins, and a withheld name stays reserved" do
    tid = account_id()
    :ok = WorkerRegistry.register_worker(tid, "w", self(), [tool_def("wait"), tool_def("search")])
    policy = %ToolPolicy{builtins: ["list_agents"]}

    tools = Catalog.for_account(tid, policy: policy, extra: [tool("ask_human"), tool("mine")])
    names = names(tools)

    assert "list_agents" in names
    assert "search" in names
    assert "mine" in names

    for withheld <- ["wait", "ask_human", "launch_agent", "inspect_run", "history_query"] do
      refute withheld in names
    end

    WorkerRegistry.unregister_worker(tid, "w")
  end

  test "an empty builtins list offers no built-ins at all" do
    tid = account_id()
    tools = Catalog.for_account(tid, policy: %ToolPolicy{builtins: []}, extra: [tool("mine")])

    assert names(tools) == ["mine"]
  end

  test "with no worker of its own, a tenant still has the built-ins and the agent's own" do
    tid = account_id()
    names = names(Catalog.for_account(tid, extra: [tool("mine")]))

    assert "mine" in names
    assert "ask_human" in names

    # No tool worker for this account, yet LLM dispatch is available: it falls
    # back to :default-account workers and tool dispatch does not. The pair is
    # coherent, and a caller reading an empty tool list needs to know that.
    assert %{workers_connected: 0, llm_available: true} = Catalog.availability(tid)
  end

  test "a worker tool carries the pack its worker put it in" do
    tid = account_id()
    :ok = WorkerRegistry.register_worker(tid, "w", self(), [Map.put(tool_def("provision"), "pack", "coding"), tool_def("loose")])

    tools = Catalog.for_account(tid)
    assert %{pack: "coding"} = Enum.find(tools, &(&1.name == "provision"))
    assert %{pack: nil} = Enum.find(tools, &(&1.name == "loose"))

    policy = %ToolPolicy{mode: :allowlist, packs: ["coding"]}
    assert "provision" in names(Catalog.for_account(tid, policy: policy))
    refute "loose" in names(Catalog.for_account(tid, policy: policy))

    WorkerRegistry.unregister_worker(tid, "w")
  end

  describe "entries/2" do
    alias Norns.Tools.WorkerTools

    setup do
      account = create_account()
      on_exit(fn -> WorkerRegistry.unregister_worker(account.id, "live") end)
      %{account: account}
    end

    test "lists live and gone workers' tools, copies together, differing definitions flagged", %{account: account} do
      coding = Map.put(tool_def("provision"), "pack", "coding")

      :ok = WorkerTools.record(account.id, "live", [coding, tool_def("search")])
      :ok = WorkerTools.record(account.id, "old", [coding, Map.put(tool_def("search"), "description", "other")])
      :ok = WorkerRegistry.register_worker(account.id, "live", self(), [coding, tool_def("search")])

      entries = Catalog.entries(account.id)
      provision = Enum.find(entries, &(&1.name == "provision"))
      search = Enum.find(entries, &(&1.name == "search"))

      assert provision.pack == "coding"
      assert provision.status == :live
      assert [%{worker_id: "live", status: :live}, %{worker_id: "old", status: :gone}] = provision.workers
      refute provision.conflict?
      assert search.conflict?
      assert [%{description: _, workers: [_]}, %{workers: [_]}] = search.definitions
      assert [%{workers: [_, _]}] = provision.definitions

      # Packed tools sort first, by pack.
      assert hd(entries).name == "provision"
    end

    test "different definitions for different agents are not a conflict", %{account: account} do
      {:ok, a} = Norns.Agents.create_agent(account.id, %{name: "a", slug: "a"})
      {:ok, b} = Norns.Agents.create_agent(account.id, %{name: "b", slug: "b"})

      :ok = WorkerTools.record(account.id, "wa", [tool_def("now")], agents: [a.id])
      :ok = WorkerTools.record(account.id, "wb", [Map.put(tool_def("now"), "description", "other")], agents: [b.id])
      :ok = WorkerTools.record(account.id, "wall", [tool_def("fetch")])
      :ok = WorkerTools.record(account.id, "wb2", [Map.put(tool_def("fetch"), "description", "other")], agents: [b.id])

      entries = Catalog.entries(account.id)
      now = Enum.find(entries, &(&1.name == "now"))
      fetch = Enum.find(entries, &(&1.name == "fetch"))

      refute now.conflict?
      assert length(now.definitions) == 2
      # A worker serving every agent meets b's worker.
      assert fetch.conflict?
    end

    test "offered_to follows each subagent's tool policy, packs included", %{account: account} do
      :ok = WorkerTools.record(account.id, "old", [Map.put(tool_def("provision"), "pack", "coding"), tool_def("search")])

      create_subagent(account, %{name: "open-one"})
      create_subagent(account, %{name: "coder", model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["coding"]}}})

      entries = Catalog.entries(account.id)
      assert Enum.sort(Enum.find(entries, &(&1.name == "provision")).offered_to) == ["coder", "open-one"]
      assert Enum.find(entries, &(&1.name == "search")).offered_to == ["open-one"]
    end

    test "agent_id narrows to the tools of workers serving that agent", %{account: account} do
      {:ok, other} = Norns.Agents.create_agent(account.id, %{"name" => "Other"})
      :ok = WorkerTools.record(account.id, "everyone", [tool_def("shared")])
      :ok = WorkerTools.record(account.id, "mine", [tool_def("private")], agents: [other.id])
      :ok = WorkerTools.record(account.id, "theirs", [tool_def("elsewhere")], agents: [other.id + 1000])

      names = account.id |> Catalog.entries(agent_id: other.id) |> names()
      assert Enum.sort(names) == ["private", "shared"]
    end

    test "a serverless worker's declared tools are listed asleep", %{account: account} do
      {:ok, _} =
        Norns.Workers.ServerlessWorkers.create_serverless_worker(%{
          account_id: account.id,
          worker_id: "lambda",
          wake_url: "https://example.com/wake",
          tools: [Map.put(tool_def("ocr"), "pack", "docs")],
          agents: "all"
        })

      assert [%{name: "ocr", pack: "docs", status: :asleep}] = Catalog.entries(account.id)
      Norns.Workers.WorkerRegistry.unregister_serverless_worker(account.id, "lambda")
    end
  end
end
