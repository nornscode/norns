defmodule Norns.Subagents.ProcessToolSettingsTest do
  @moduledoc """
  A tool task carries its subagent's settings for the tool's pack, and the
  run's agent. An agent is never offered, or sent a call to, a tool name its
  workers define two different ways.
  """

  use Norns.DataCase, async: false

  alias Norns.{Agents, Runs}
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool
  alias Norns.Workers.WorkerRegistry

  setup do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    %{account: account, pls: pls}
  end

  defp start_worker(account, tools, opts \\ []) do
    {:ok, worker} =
      Norns.TestWorker.start_link(
        Keyword.merge([account: account.id, name: nil, tools: tools, observer: self()], opts)
      )

    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)
    worker
  end

  defp tool(name, pack, description \\ "d"),
    do: %Tool{name: name, pack: pack, description: description, input_schema: %{}, handler: fn _ -> {:ok, "done"} end}

  defp call_once(name) do
    LLM.set_responses([
      %{content: [%{"type" => "tool_use", "id" => "t1", "name" => name, "input" => %{}}], stop_reason: "tool_use"},
      %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
    ])
  end

  defp run!(account, subagent) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go")

    receive do
      {:completed, %{run_id: ^run_id}} -> run_id
    after
      5_000 -> flunk("run did not complete")
    end
  end

  test "the task gets the settings of the tool's pack, and the agent id", %{account: account, pls: pls} do
    start_worker(account, [tool("github_prs", "github"), tool("now", nil)])

    subagent =
      create_subagent(account, %{
        agent_id: pls.id,
        model_config: %{
          "tools" => %{
            "mode" => "allowlist",
            "packs" => ["github"],
            "allowed_tools" => ["now"],
            "settings" => %{"github" => %{"repos" => ["nornscode/norns"]}, "linear" => %{"teams" => ["ENG"]}}
          }
        }
      })

    call_once("github_prs")
    run!(account, subagent)
    assert_received {:tool_task, %{tool_name: "github_prs", settings: %{"repos" => ["nornscode/norns"]}, agent_id: agent_id}}
    assert agent_id == pls.id

    call_once("now")
    run!(account, subagent)
    assert_received {:tool_task, %{tool_name: "now", settings: settings}}
    assert settings == %{}
  end

  test "two definitions of one name are withheld and a call to it is refused", %{account: account, pls: pls} do
    start_worker(account, [tool("now", nil, "UTC time")], worker_id: "app")
    start_worker(account, [tool("now", "basics", "Local time"), tool("web_search", "web")], worker_id: "shared")

    names = account.id |> WorkerRegistry.available_tools(agent: pls.id) |> Enum.map(& &1.name)
    assert names == ["web_search"]
    assert WorkerRegistry.conflicting_tools(account.id, agent: pls.id) == ["now"]
    # The account-wide view has no agent, so no conflict to refuse.
    assert WorkerRegistry.conflicting_tools(account.id) == []

    subagent = create_subagent(account, %{agent_id: pls.id})
    call_once("now")
    run_id = run!(account, subagent)

    refute_received {:tool_task, %{tool_name: "now"}}

    assert [%{payload: %{"reason" => "definition_conflict", "tool_name" => "now"}}] =
             run_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == "tool_call_denied"))
  end

  test "copies of one definition are one tool", %{account: account, pls: pls} do
    start_worker(account, [tool("now", "basics", "Time")], worker_id: "a")
    start_worker(account, [tool("now", "basics", "Time")], worker_id: "b")

    assert [%{name: "now"}] = WorkerRegistry.available_tools(account.id, agent: pls.id)
    assert WorkerRegistry.conflicting_tools(account.id, agent: pls.id) == []
  end
end
