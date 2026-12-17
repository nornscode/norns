defmodule Norns.Subagents.ProcessOnDemandToolsTest do
  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  setup do
    account = create_account()

    {:ok, worker} =
      Norns.TestWorker.start_link(
        account: account.id,
        name: nil,
        capabilities: [:tools],
        tools: tools()
      )

    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)
    %{account: account}
  end

  defp tool(name, pack, description) do
    %Tool{
      name: name,
      pack: pack,
      description: description,
      input_schema: %{"type" => "object", "properties" => %{}},
      handler: fn _ -> {:ok, "result from #{name}"} end
    }
  end

  defp tools do
    [
      tool("now", nil, "The current time."),
      tool("mail_search", "mail", "Search the inbox."),
      tool("mail_archive", "mail", "Archive messages."),
      tool("github_pr", "github", "Read a pull request.")
    ]
  end

  defp on_demand_subagent(account, extra \\ %{}) do
    create_subagent(account, %{
      model_config: %{
        "tools" => Map.merge(%{"load" => "on_demand", "always_loaded" => ["now"]}, extra)
      }
    })
  end

  defp run(account, subagent, responses) do
    LLM.set_responses(responses)

    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    SubagentProcess.send_message(pid, "go")

    receive do
      {:completed, _} -> :ok
    after
      5000 -> flunk("run did not complete")
    end

    run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
    {run, Runs.list_events(run.id)}
  end

  defp requests(events), do: Enum.filter(events, &(&1.event_type == "llm_request"))

  defp done, do: %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}

  defp call(id, name, input),
    do: %{
      content: [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}],
      stop_reason: "tool_use"
    }

  test "offers built-ins, always_loaded and find_tools, with the rest by name only", %{
    account: account
  } do
    {_run, events} = run(account, on_demand_subagent(account), [done()])

    [request] = requests(events)
    offered = request.payload["tools"]

    assert "now" in offered
    assert "find_tools" in offered
    assert "wait" in offered
    refute "mail_search" in offered
    refute "github_pr" in offered
    assert request.payload["deferred_tools"] == 3

    [%{opts: opts}] = LLM.calls()
    find = Enum.find(opts[:tools], &(&1["name"] == "find_tools"))
    assert find["description"] =~ "github: github_pr"
    assert find["description"] =~ "mail: mail_search, mail_archive"
  end

  test "a pack named in always_loaded is offered in full", %{account: account} do
    subagent = on_demand_subagent(account, %{"always_loaded" => ["mail"]})
    {_run, events} = run(account, subagent, [done()])

    [request] = requests(events)
    assert "mail_search" in request.payload["tools"]
    assert "mail_archive" in request.payload["tools"]
    refute "now" in request.payload["tools"]
  end

  test "find_tools loads by pack and the next step offers the tools", %{account: account} do
    {run, events} =
      run(account, on_demand_subagent(account), [
        call("c1", "find_tools", %{"packs" => ["mail"]}),
        call("c2", "mail_search", %{}),
        done()
      ])

    assert run.status == "completed"
    [first, second, third] = requests(events)

    refute "mail_search" in first.payload["tools"]
    assert "mail_search" in second.payload["tools"]
    assert "mail_archive" in second.payload["tools"]
    refute "github_pr" in second.payload["tools"]
    assert second.payload["deferred_tools"] == 1
    assert "mail_search" in third.payload["tools"]

    found =
      Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "c1"))

    assert found.payload["kind"] == "find_tools"
    assert found.payload["data"]["loaded"] == ["mail_search", "mail_archive"]
    assert found.payload["content"] =~ "mail_search: Search the inbox."

    searched =
      Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "c2"))

    assert searched.payload["content"] == "result from mail_search"
  end

  test "find_tools loads by name and by search, and names what it could not find", %{
    account: account
  } do
    {_run, events} =
      run(account, on_demand_subagent(account), [
        call("c1", "find_tools", %{"names" => ["github_pr", "nope"], "query" => "archive"}),
        done()
      ])

    found =
      Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "c1"))

    assert found.payload["data"]["loaded"] == ["github_pr", "mail_archive"]
    assert found.payload["data"]["unknown"] == ["nope"]

    [_, second] = requests(events)
    assert "github_pr" in second.payload["tools"]
    assert "mail_archive" in second.payload["tools"]
    refute "mail_search" in second.payload["tools"]
  end

  test "find_tools with nothing to find is an error the model can recover from", %{
    account: account
  } do
    {run, events} =
      run(account, on_demand_subagent(account), [call("c1", "find_tools", %{}), done()])

    assert run.status == "completed"

    found =
      Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "c1"))

    assert found.payload["is_error"] == true
  end

  test "an allowed tool called without loading it is still served", %{account: account} do
    {_run, events} =
      run(account, on_demand_subagent(account), [call("c1", "github_pr", %{}), done()])

    result =
      Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "c1"))

    assert result.payload["content"] == "result from github_pr"

    # Called, so offered from then on.
    [_, second] = requests(events)
    assert "github_pr" in second.payload["tools"]
  end

  test "loaded tools stay offered on the conversation's next run", %{account: account} do
    subagent = on_demand_subagent(account)

    LLM.set_responses([call("c1", "find_tools", %{"names" => ["github_pr"]}), done(), done()])
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    SubagentProcess.send_message(pid, "first")
    assert_receive {:completed, _}, 5000
    SubagentProcess.send_message(pid, "second")
    assert_receive {:completed, _}, 5000

    run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
    [request] = run.id |> Runs.list_events() |> requests()
    assert "github_pr" in request.payload["tools"]
  end

  test "without on-demand loading, find_tools is not offered and a call to it is denied", %{
    account: account
  } do
    subagent =
      create_subagent(account, %{
        model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["mail"]}}
      })

    {_run, events} =
      run(account, subagent, [call("c1", "find_tools", %{"names" => ["x"]}), done()])

    [first | _] = requests(events)
    refute "find_tools" in first.payload["tools"]
    assert "mail_search" in first.payload["tools"]
    refute Map.has_key?(first.payload, "deferred_tools")

    denial = Enum.find(events, &(&1.event_type == "tool_call_denied"))
    assert denial.payload["tool_name"] == "find_tools"
  end
end
