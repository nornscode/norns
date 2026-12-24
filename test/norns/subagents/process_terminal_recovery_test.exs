defmodule Norns.Subagents.ProcessTerminalRecoveryTest do
  @moduledoc """
  Terminal work stays terminal (docs/reliability.md, guarantee 4).

  A run's end is written in two places, the log (`run_completed`,
  `run_failed`) and the run row's status. A crash between them leaves a
  terminal log under an active row, and boot recovery picks the row up as an
  orphan. Recovery must take the log's word for it: reconcile the row and the
  saved conversation without asking the model again, launching anything or
  writing a second terminal event, however many times it runs.
  """

  use Norns.DataCase, async: false

  alias Norns.Conversations
  alias Norns.Runs
  alias Norns.Runs.Run
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM
  alias Norns.Workers.ResumeSubagents

  setup do
    account = create_account()
    subagent = create_subagent(account)
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "SHOULD NOT BE ASKED"}], stop_reason: "end_turn"}])
    %{account: account, subagent: subagent}
  end

  # A run whose model answered and whose end is in the log, with the row
  # left as the crash found it.
  defp finished_in_log(account, subagent, terminal, opts \\ []) do
    key = Keyword.get(opts, :key, "conv-#{System.unique_integer([:positive])}")
    {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, key)

    {:ok, run} =
      Runs.create_run(
        Map.merge(
          %{
            subagent_id: subagent.id,
            account_id: account.id,
            conversation_id: conversation.id,
            trigger_type: "message",
            input: %{"user_message" => "hello"},
            status: Keyword.get(opts, :status, "running")
          },
          Keyword.get(opts, :attrs, %{})
        )
      )

    Runs.append_event(run, %{event_type: "run_started", source: "system"})

    Runs.append_event(run, %{
      event_type: "llm_request",
      source: "system",
      payload: %{"step" => 1, "message_count" => 1, "messages" => [%{"role" => "user", "content" => "hello"}]}
    })

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{"content" => "hi there", "finish_reason" => "stop", "step" => 1, "usage" => %{"input_tokens" => 3, "output_tokens" => 2}}
    })

    {:ok, _} = Runs.append_event(run, terminal)
    {Runs.get_run!(run.id), conversation}
  end

  defp completed_event, do: %{event_type: "run_completed", source: "system", payload: %{"output" => "hi there"}}

  defp failed_event(code \\ "provider_error", message \\ "boom") do
    %{
      event_type: "run_failed",
      source: "system",
      payload: %{"error_class" => "external", "error_code" => code, "message" => message, "error" => message, "retry_decision" => "terminal"}
    }
  end

  defp cancelled_event do
    {:ok, event} =
      Norns.Runs.Cancel.error()
      |> Norns.Runtime.Errors.to_metadata()
      |> Map.put("retry_decision", "terminal")
      |> Norns.Runtime.Events.run_failed()

    event
  end

  # Recover the way a node does after a restart, then stop the process, twice.
  defp recover_twice(subagent) do
    for _ <- 1..2 do
      ResumeSubagents.resume_orphans()
      Process.sleep(250)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Norns.SubagentSupervisor) do
        DynamicSupervisor.terminate_child(Norns.SubagentSupervisor, pid)
      end
    end

    _ = subagent
  end

  defp assert_eventually(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && assert_eventually(fun, tries - 1)
    end
  end

  defp count(run_id, type), do: run_id |> Runs.list_events() |> Enum.count(&(&1.event_type == type))

  defp assert_no_repeat(run_id) do
    assert count(run_id, "llm_request") == 1
    assert count(run_id, "llm_response") == 1
    assert count(run_id, "run_completed") + count(run_id, "run_failed") == 1
    assert LLM.calls() == []
    assert Repo.aggregate(from(r in Run, where: r.parent_run_id == ^run_id), :count) == 0
  end

  test "a completed log under a running row is reconciled, not run again", ctx do
    {run, conversation} = finished_in_log(ctx.account, ctx.subagent, completed_event())

    recover_twice(ctx.subagent)

    assert_no_repeat(run.id)
    run = Runs.get_run!(run.id)
    assert run.status == "completed"
    assert run.output == "hi there"

    messages = Conversations.get_conversation!(conversation.id).messages
    assert Enum.map(messages, & &1["content"]) == ["hello", "hi there"]
    assert Enum.all?(messages, &(&1["run_id"] == run.id))
  end

  test "a failed log under a waiting row is reconciled to failed", ctx do
    {run, _conversation} = finished_in_log(ctx.account, ctx.subagent, failed_event(), status: "waiting")

    recover_twice(ctx.subagent)

    assert_no_repeat(run.id)
    run = Runs.get_run!(run.id)
    assert run.status == "failed"
    assert run.failure_metadata["error_code"] == "provider_error"
    assert run.failure_metadata["message"] == "boom"
  end

  test "a cancelled log is reconciled to cancelled, and a second cancel is refused", ctx do
    {run, _conversation} = finished_in_log(ctx.account, ctx.subagent, cancelled_event())

    # Cancelling the stale row before recovery reaches it must not write a
    # second end over the first; it settles the run from its log instead.
    assert {:error, :finished} = Norns.Runs.Cancel.cancel(run)
    assert_eventually(fn -> Runs.get_run!(run.id).status == "failed" end)
    assert {:error, :finished} = Norns.Runs.Cancel.cancel(Runs.get_run!(run.id))

    recover_twice(ctx.subagent)

    assert_no_repeat(run.id)
    run = Runs.get_run!(run.id)
    assert run.status == "failed"
    assert run.failure_metadata["error_code"] == "cancelled"
  end

  test "a cancel of a stale completed row keeps the completion", ctx do
    {run, _conversation} = finished_in_log(ctx.account, ctx.subagent, completed_event())

    assert {:error, :finished} = Norns.Runs.Cancel.cancel(run)
    assert_eventually(fn -> Runs.get_run!(run.id).status == "completed" end)
    assert_no_repeat(run.id)

    run = Runs.get_run!(run.id)
    assert run.status == "completed"
    assert run.output == "hi there"
  end

  test "the end of a run is written with its row, or not at all", ctx do
    {:ok, run} =
      Runs.create_run(%{subagent_id: ctx.subagent.id, account_id: ctx.account.id, trigger_type: "message", input: %{}, status: "running"})

    {:ok, event} = Norns.Runtime.Events.run_completed(%{"output" => "done"})

    # The row update fails: the event goes with it, and recovery will resume
    # an active row with no end in its log rather than one with an end.
    assert {:error, %Ecto.Changeset{}} = Runs.end_run(run, event, %{status: "bogus"})
    assert count(run.id, "run_completed") == 0
    assert Runs.get_run!(run.id).status == "running"

    # Whatever `also` writes rolls back too.
    assert_raise RuntimeError, fn -> Runs.end_run(run, event, %{status: "completed"}, fn _ -> raise "boom" end) end
    assert count(run.id, "run_completed") == 0
    assert Runs.get_run!(run.id).status == "running"

    assert {:ok, %Run{status: "completed"}} = Runs.end_run(run, event, %{status: "completed", output: "done"})
    assert count(run.id, "run_completed") == 1

    # The first end stands: a second is refused, row and log untouched.
    {:ok, failed} = Norns.Runtime.Events.run_failed(failed_event().payload)
    assert {:error, :ended} = Runs.end_run(run, failed, %{status: "failed"})
    assert count(run.id, "run_failed") == 0
    assert Runs.get_run!(run.id).status == "completed"
  end

  test "a superseded log under a running row is reconciled, and the conversation left to the successor", ctx do
    {successor, _} = finished_in_log(ctx.account, ctx.subagent, completed_event())

    {run, conversation} =
      finished_in_log(ctx.account, ctx.subagent, %{
        event_type: "run_superseded",
        source: "system",
        payload: %{"input_policy" => "steer", "step" => 1, "superseded_by_run_id" => successor.id}
      })

    {:ok, _} = Conversations.update_conversation(conversation, %{messages: [%{"role" => "user", "content" => "the successor's"}]})
    recover_twice(ctx.subagent)

    assert count(run.id, "llm_request") == 1
    assert count(run.id, "run_superseded") == 1
    assert count(run.id, "run_completed") + count(run.id, "run_failed") == 0
    assert LLM.calls() == []

    run = Runs.get_run!(run.id)
    assert run.status == "superseded"
    assert run.superseded_by_run_id == successor.id
    assert Enum.map(Conversations.get_conversation!(conversation.id).messages, & &1["content"]) == ["the successor's"]
  end

  # A run cancelled while orphaned (`Runs.Cancel`): its log ends with the
  # model's calls unanswered, as no process was there to settle them.
  defp cancelled_while_asking(account, subagent) do
    {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, "asking")

    {:ok, run} =
      Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, conversation_id: conversation.id, trigger_type: "message", input: %{"user_message" => "book it"}, status: "waiting"})

    calls = [
      %{"id" => "call_ask", "name" => "ask_human", "arguments" => %{"question" => "7pm?"}},
      %{"id" => "call_search", "name" => "web_search", "arguments" => %{"query" => "shows"}}
    ]

    Runs.append_event(run, %{event_type: "run_started", source: "system"})
    Runs.append_event(run, %{event_type: "llm_request", source: "system", payload: %{"step" => 1, "message_count" => 1, "messages" => [%{"role" => "user", "content" => "book it"}]}})
    Runs.append_event(run, %{event_type: "llm_response", source: "system", payload: %{"content" => "", "tool_calls" => calls, "finish_reason" => "tool_call", "step" => 1}})
    Runs.append_event(run, %{event_type: "tool_call", source: "system", payload: %{"tool_call_id" => "call_search", "name" => "web_search", "arguments" => %{"query" => "shows"}, "step" => 1}})
    Runs.append_event(run, %{event_type: "waiting_for_user", source: "system", payload: %{"tool_call_id" => "call_ask", "question" => "7pm?", "step" => 1}})
    {:ok, _} = Runs.append_event(run, cancelled_event())
    {Runs.get_run!(run.id), conversation}
  end

  test "a cancel that left calls open is settled with a result for each, and nothing is sent", ctx do
    {run, conversation} = cancelled_while_asking(ctx.account, ctx.subagent)
    before = Runs.list_events(run.id)

    recover_twice(ctx.subagent)

    assert Runs.get_run!(run.id).status == "failed"
    assert length(Runs.list_events(run.id)) == length(before)
    assert LLM.calls() == []

    messages = Conversations.get_conversation!(conversation.id).messages
    [assistant | answers] = Enum.drop_while(messages, &(&1["role"] != "assistant"))
    assert Enum.map(assistant["tool_calls"], & &1["id"]) == ["call_ask", "call_search"]
    assert Enum.map(answers, &{&1["role"], &1["tool_call_id"], &1["is_error"]}) == [{"tool", "call_ask", true}, {"tool", "call_search", true}]
  end

  test "a process that settled a superseded run takes up the conversation as the successor left it", ctx do
    key = "superseded-#{System.unique_integer([:positive])}"
    {successor, _} = finished_in_log(ctx.account, ctx.subagent, completed_event())

    {run, conversation} =
      finished_in_log(ctx.account, ctx.subagent, %{event_type: "run_superseded", source: "system", payload: %{"input_policy" => "steer", "step" => 1, "superseded_by_run_id" => successor.id}}, key: key)

    {:ok, _} =
      Conversations.update_conversation(conversation, %{
        messages: [%{"role" => "user", "content" => "hello"}, %{"role" => "user", "content" => "actually, interrupt"}],
        summary: "the successor's summary"
      })

    Norns.Workers.ResumeSubagents.resume(run)
    Process.sleep(200)

    LLM.set_responses([%{content: [%{"type" => "text", "text" => "next"}], stop_reason: "end_turn"}])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")
    {:ok, next_id} = Norns.Subagents.Registry.send_message(ctx.account.id, ctx.subagent.id, "and now", conversation_key: key)
    assert_receive {:completed, %{run_id: ^next_id}}, 5000

    request = next_id |> Runs.list_events() |> Enum.find(&(&1.event_type == "llm_request"))
    assert Enum.map(request.payload["messages"], & &1["content"]) == ["hello", "actually, interrupt", "and now"]
    assert request.payload["summary"] == "the successor's summary"
  end

  test "a superseded child settled on recovery sends its lead no notice", ctx do
    lead = create_subagent(ctx.account, %{name: "lead"})
    {:ok, lead_run} = Runs.create_run(%{subagent_id: lead.id, account_id: ctx.account.id, trigger_type: "message", input: %{}, status: "completed"})

    {run, _} =
      finished_in_log(ctx.account, ctx.subagent, %{event_type: "run_superseded", source: "system", payload: %{"input_policy" => "interrupt", "step" => 1}},
        attrs: %{origin: %{"notify" => true, "run_id" => lead_run.id}, parent_run_id: lead_run.id, depth: 1}
      )

    recover_twice(ctx.subagent)

    assert Runs.get_run!(run.id).status == "superseded"
    assert Repo.aggregate(from(r in Run, where: r.subagent_id == ^lead.id), :count) == 1
    assert LLM.calls() == []
  end

  test "a completed child settled on recovery still sends its lead the notice", ctx do
    lead = create_subagent(ctx.account, %{name: "lead"})
    {:ok, lead_run} = Runs.create_run(%{subagent_id: lead.id, account_id: ctx.account.id, trigger_type: "message", input: %{}, status: "completed"})
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "noted"}], stop_reason: "end_turn"}])

    finished_in_log(ctx.account, ctx.subagent, completed_event(), attrs: %{origin: %{"notify" => true, "run_id" => lead_run.id}, parent_run_id: lead_run.id, depth: 1})
    recover_twice(ctx.subagent)

    notified = Repo.all(from(r in Run, where: r.subagent_id == ^lead.id and r.trigger_type == "child"))
    assert length(notified) == 1
  end

  test "a conversation written as part of a run's end rolls back with it", ctx do
    {:ok, conversation} = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, "rollback")

    {:ok, run} =
      Runs.create_run(%{subagent_id: ctx.subagent.id, account_id: ctx.account.id, conversation_id: conversation.id, trigger_type: "message", input: %{}, status: "running"})

    {:ok, event} = Norns.Runtime.Events.run_completed(%{"output" => "done"})

    assert_raise RuntimeError, fn ->
      Runs.end_run(run, event, %{status: "completed"}, fn _run ->
        {:ok, _} = Conversations.update_conversation(conversation, %{messages: [%{"role" => "assistant", "content" => "done"}]})
        raise "the write after it failed"
      end)
    end

    assert Conversations.get_conversation!(conversation.id).messages == []
    assert count(run.id, "run_completed") == 0
    assert Runs.get_run!(run.id).status == "running"
  end

  test "a live run's end is one write: event, row and conversation agree", ctx do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")
    {:ok, run_id} = Norns.Subagents.Registry.send_message(ctx.account.id, ctx.subagent.id, "hi", conversation_key: "live")
    assert_receive {:completed, %{run_id: ^run_id}}, 5000

    run = Runs.get_run!(run_id)
    assert run.status == "completed"
    assert count(run_id, "run_completed") == 1
    completed = run_id |> Runs.list_events() |> Enum.find(&(&1.event_type == "run_completed"))
    assert completed.payload["output"] == run.output
    assert List.last(run.conversation.messages)["content"] == "done"
  end

  test "a parent waiting on a child whose row went stale gets the child's result once", ctx do
    child_subagent = create_subagent(ctx.account, %{name: "child-agent"})

    {:ok, parent_run} =
      Runs.create_run(%{
        subagent_id: ctx.subagent.id,
        account_id: ctx.account.id,
        trigger_type: "message",
        input: %{"user_message" => "Delegate"},
        status: "running"
      })

    {child_run, _} =
      finished_in_log(ctx.account, child_subagent, completed_event(), attrs: %{parent_run_id: parent_run.id, depth: 1})

    calls = [%{"id" => "call_launch", "name" => "launch_agent", "arguments" => %{"agent_name" => "child-agent", "message" => "go"}}]
    Runs.append_event(parent_run, %{event_type: "run_started", source: "system"})

    Runs.append_event(parent_run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{"content" => "", "tool_calls" => calls, "finish_reason" => "tool_call", "step" => 1}
    })

    Runs.append_event(parent_run, %{
      event_type: "tool_call",
      source: "system",
      payload: %{"tool_call_id" => "call_launch", "name" => "launch_agent", "arguments" => hd(calls)["arguments"], "step" => 1}
    })

    Runs.append_event(parent_run, %{
      event_type: "subagent_launched",
      source: "system",
      payload: %{"tool_call_id" => "call_launch", "child_agent_name" => "child-agent", "child_run_id" => to_string(child_run.id), "step" => 1}
    })

    LLM.set_responses([%{content: [%{"type" => "text", "text" => "parent done"}], stop_reason: "end_turn"}])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")

    {:ok, _pid} =
      SubagentProcess.start_link(subagent_id: ctx.subagent.id, account_id: ctx.account.id, resume_run_id: parent_run.id)

    assert_receive {:completed, %{run_id: run_id}} when run_id == parent_run.id, 5000

    results =
      parent_run.id
      |> Runs.list_events()
      |> Enum.filter(&(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "call_launch"))

    assert [result] = results
    assert result.payload["content"] == "hi there"
    assert Runs.get_run!(child_run.id).status == "completed"
    assert count(child_run.id, "llm_request") == 1
    assert count(child_run.id, "run_completed") == 1
    assert Repo.aggregate(from(r in Run, where: r.subagent_id == ^child_subagent.id), :count) == 1
  end
end
