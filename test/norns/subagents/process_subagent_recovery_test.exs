defmodule Norns.Subagents.ProcessSubagentRecoveryTest do
  @moduledoc """
  What happens to an in-flight `launch_agent` when the parent crashes.

  The child is the expensive half of a delegation, so resume has to pick up the
  run the parent's own event log points at rather than starting a fresh one.
  """

  use Norns.DataCase, async: false

  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Conversations
  alias Norns.TestWorker.LLM
  alias Norns.Runs
  alias Norns.Runs.Run

  setup do
    account = create_account()
    parent = create_subagent(account, %{name: "parent-agent"})
    child = create_subagent(account, %{name: "child-agent"})

    %{account: account, parent: parent, child: child}
  end

  # A parent that dispatched `launch_subagent` and died before the result landed.
  # `:checkpoint` reproduces the `:every_step` policy, where a checkpoint lands
  # between the llm_response and the launch and clears the pending call.
  defp crashed_parent_run(account, parent, child_run_id, opts \\ []) do
    tool_calls = [
      %{
        "id" => "call_launch",
        "name" => "launch_agent",
        "arguments" => %{"agent_name" => "child-agent", "message" => "Do the thing"}
      }
    ]

    {:ok, run} =
      Runs.create_run(%{
        subagent_id: parent.id,
        account_id: account.id,
        conversation_id: Keyword.get(opts, :conversation_id),
        trigger_type: "message",
        input: %{"user_message" => "Delegate this"},
        status: "running"
      })

    Runs.append_event(run, %{event_type: "run_started", source: "system"})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{
        "content" => "",
        "tool_calls" => tool_calls,
        "finish_reason" => "tool_call",
        "step" => 1,
        "usage" => %{}
      }
    })

    if Keyword.get(opts, :checkpoint, false) do
      Runs.append_event(run, %{
        event_type: "checkpoint_saved",
        source: "system",
        payload: %{
          "messages" => [
            %{"role" => "user", "content" => "Delegate this"},
            %{"role" => "assistant", "content" => "", "tool_calls" => tool_calls}
          ],
          "step" => 1
        }
      })
    end

    Runs.append_event(run, %{
      event_type: "tool_call",
      source: "system",
      payload: %{
        "tool_call_id" => "call_launch",
        "name" => "launch_agent",
        "arguments" => %{"agent_name" => "child-agent", "message" => "Do the thing"},
        "step" => 1
      }
    })

    Runs.append_event(run, %{
      event_type: "subagent_launched",
      source: "system",
      payload: %{
        "tool_call_id" => "call_launch",
        "child_agent_name" => "child-agent",
        "child_run_id" => to_string(child_run_id),
        "step" => 1
      }
    })

    run
  end

  defp child_run(account, child, parent_run_id, attrs) do
    {:ok, run} =
      Runs.create_run(
        Map.merge(
          %{
            subagent_id: child.id,
            account_id: account.id,
            trigger_type: "message",
            input: %{"user_message" => "Do the thing"},
            status: "running",
            parent_run_id: parent_run_id,
            depth: 1
          },
          attrs
        )
      )

    run
  end

  defp run_ids_for(subagent), do: Repo.all(from r in Run, where: r.subagent_id == ^subagent.id, select: r.id)

  defp launch_results(run_id) do
    run_id
    |> Runs.list_events()
    |> Enum.filter(&(&1.event_type == "tool_result" && &1.payload["tool_call_id"] == "call_launch"))
  end

  defp resume(parent, account, run) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{parent.id}")

    {:ok, pid} =
      SubagentProcess.start_link(subagent_id: parent.id, account_id: account.id, resume_run_id: run.id)

    pid
  end

  describe "resuming a parent that was awaiting a sub-agent" do
    test "adopts a child that already finished", ctx do
      %{account: account, parent: parent, child: child} = ctx

      done = child_run(account, child, nil, %{status: "completed", output: "42"})
      parent_run = crashed_parent_run(account, parent, done.id)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "The child said 42."}], stop_reason: "end_turn"}
      ])

      resume(parent, account, parent_run)
      assert_receive {:completed, _}, 5000

      # The whole point: the finished child's work is reused, not repeated.
      assert run_ids_for(child) == [done.id]

      assert [result] = launch_results(parent_run.id)
      refute result.payload["is_error"]

      assert result.payload["kind"] == "subagent_completed"
      assert result.payload["content"] == "42"
      assert %{"run_id" => run_id, "status" => "completed"} = result.payload["data"]

      assert run_id == done.id
    end

    test "adopts a child that already failed, as an error result", ctx do
      %{account: account, parent: parent, child: child} = ctx

      dead =
        child_run(account, child, nil, %{
          status: "failed",
          failure_metadata: %{"error" => "upstream exploded", "error_class" => "internal"}
        })

      parent_run = crashed_parent_run(account, parent, dead.id)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "The child failed."}], stop_reason: "end_turn"}
      ])

      resume(parent, account, parent_run)
      assert_receive {:completed, _}, 5000

      assert run_ids_for(child) == [dead.id]

      assert [result] = launch_results(parent_run.id)
      assert result.payload["is_error"]

      assert result.payload["kind"] == "subagent_failed"
      assert result.payload["data"]["status"] == "failed"
      assert result.payload["content"] == "upstream exploded"
    end

    test "waits for a child that is still in flight, and resumes it", ctx do
      %{account: account, parent: parent, child: child} = ctx

      # Parked on ask_human and with no live process — the case where nothing
      # else would ever restart the child, so the parent has to.
      pending = child_run(account, child, nil, %{status: "waiting"})
      Runs.append_event(pending, %{event_type: "run_started", source: "system"})

      Runs.append_event(pending, %{
        event_type: "llm_response",
        source: "system",
        payload: %{
          "content" => "",
          "tool_calls" => [
            %{"id" => "call_ask", "name" => "ask_human", "arguments" => %{"question" => "Which one?"}}
          ],
          "finish_reason" => "tool_call",
          "step" => 1,
          "usage" => %{}
        }
      })

      Runs.append_event(pending, %{
        event_type: "waiting_for_user",
        source: "system",
        payload: %{"tool_call_id" => "call_ask", "question" => "Which one?", "step" => 1}
      })

      parent_run = crashed_parent_run(account, parent, pending.id)

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{child.id}")
      parent_pid = resume(parent, account, parent_run)

      # The parent brought the child back up rather than waiting out the task
      # timeout for a result no process was going to produce.
      assert_receive {:waiting_for_user, %{question: "Which one?"}}, 5000
      assert SubagentProcess.get_state(parent_pid).status == :awaiting_tools
      assert run_ids_for(child) == [pending.id]

      # Answering the child drives the parent the rest of the way.
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "The second one."}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "Child chose the second one."}], stop_reason: "end_turn"}
      ])

      assert {:ok, child_pid} = Norns.Subagents.Registry.lookup(account.id, child.id, "default")
      assert :ok = SubagentProcess.reply_to_human(child_pid, "the second one")

      # Both topics are subscribed here, so pin the parent's completion.
      parent_id = parent.id
      assert_receive {:completed, %{subagent_id: ^parent_id}}, 5000

      assert [result] = launch_results(parent_run.id)
      assert result.payload["kind"] == "subagent_completed"
      assert %{"run_id" => run_id, "status" => "completed"} = result.payload["data"]
      assert run_id == pending.id
    end

    test "reattaches once, not twice, under the default checkpoint policy", ctx do
      %{account: account, parent: parent, child: child} = ctx

      # With :on_tool_call the llm_response survives replay, so the pending
      # launch is already there. subagent_launched used to append a second copy
      # of it, and both copies got dispatched.
      done = child_run(account, child, nil, %{status: "completed", output: "once"})
      parent_run = crashed_parent_run(account, parent, done.id)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
      ])

      resume(parent, account, parent_run)
      assert_receive {:completed, _}, 5000

      assert length(launch_results(parent_run.id)) == 1
      assert run_ids_for(child) == [done.id]
    end

    test "reattaches when a checkpoint cleared the pending call", ctx do
      %{account: account, parent: parent, child: child} = ctx

      # Under :every_step the checkpoint lands before the launch, so replay has
      # to rebuild the pending call from subagent_launched alone.
      done = child_run(account, child, nil, %{status: "completed", output: "still adopted"})
      parent_run = crashed_parent_run(account, parent, done.id, checkpoint: true)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
      ])

      resume(parent, account, parent_run)
      assert_receive {:completed, _}, 5000

      assert run_ids_for(child) == [done.id]

      assert [result] = launch_results(parent_run.id)
      assert result.payload["kind"] == "subagent_completed"
      assert result.payload["content"] == "still adopted"
    end

    test "reports a vanished child rather than silently relaunching", ctx do
      %{account: account, parent: parent, child: child} = ctx

      parent_run = crashed_parent_run(account, parent, 999_999)

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "I lost the child."}], stop_reason: "end_turn"}
      ])

      resume(parent, account, parent_run)
      assert_receive {:completed, _}, 5000

      # Relaunching would look like recovery while quietly doubling the bill.
      assert run_ids_for(child) == []

      assert [result] = launch_results(parent_run.id)
      assert result.payload["is_error"]
      assert result.payload["kind"] == "subagent_missing"
      assert result.payload["data"]["run_id"] == 999_999
    end

    test "resumes a per_parent child under its stable key, with its history", ctx do
      %{account: account, parent: parent} = ctx

      coder = create_subagent(account, %{name: "coder-agent", model_config: %{"subagent_conversation" => "per_parent"}})
      {:ok, session} = Conversations.find_or_create_conversation(parent.id, account.id, "session")
      key = "subagent:#{session.id}"

      # An earlier assignment in the same session, which the coder should
      # still have when it comes back.
      {:ok, coder_conversation} = Conversations.find_or_create_conversation(coder.id, account.id, key)

      {:ok, coder_conversation} =
        Conversations.update_conversation(coder_conversation, %{
          messages: [
            %{"role" => "user", "content" => "Earlier assignment"},
            %{"role" => "assistant", "content" => "Earlier result"}
          ]
        })

      pending = child_run(account, coder, nil, %{status: "waiting", conversation_id: coder_conversation.id})
      Runs.append_event(pending, %{event_type: "run_started", source: "system"})

      Runs.append_event(pending, %{
        event_type: "llm_response",
        source: "system",
        payload: %{
          "content" => "",
          "tool_calls" => [
            %{"id" => "call_ask", "name" => "ask_human", "arguments" => %{"question" => "Which one?"}}
          ],
          "finish_reason" => "tool_call",
          "step" => 1,
          "usage" => %{}
        }
      })

      Runs.append_event(pending, %{
        event_type: "waiting_for_user",
        source: "system",
        payload: %{"tool_call_id" => "call_ask", "question" => "Which one?", "step" => 1}
      })

      parent_run = crashed_parent_run(account, parent, pending.id, conversation_id: session.id)

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{coder.id}")
      resume(parent, account, parent_run)

      # Brought back under the key the launch used, where the next launch from
      # this session will look for it — not under "default".
      assert_receive {:waiting_for_user, %{question: "Which one?"}}, 5000
      assert {:ok, coder_pid} = Norns.Subagents.Registry.lookup(account.id, coder.id, key)
      assert :error = Norns.Subagents.Registry.lookup(account.id, coder.id, "default")

      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "The second one."}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "Coder chose the second one."}], stop_reason: "end_turn"}
      ])

      assert :ok = SubagentProcess.reply_to_human(coder_pid, "the second one")

      parent_id = parent.id
      assert_receive {:completed, %{subagent_id: ^parent_id}}, 5000

      assert [result] = launch_results(parent_run.id)
      assert result.payload["kind"] == "subagent_completed"
      assert result.payload["data"]["run_id"] == pending.id
      assert run_ids_for(coder) == [pending.id]

      # The crash cost the coder nothing it knew before it.
      contents = Enum.map(Conversations.get_conversation!(coder_conversation.id).messages, & &1["content"])
      assert "Earlier assignment" in contents
      assert "Do the thing" in contents
    end
  end

  describe "concurrent launches of the same agent" do
    test "resolve independently instead of colliding", ctx do
      %{account: account, parent: parent, child: child} = ctx

      # pending_subagents used to be keyed by child subagent id, so the second
      # launch overwrote the first and one call never got a result.
      LLM.set_responses([
        %{
          content: [
            %{
              "type" => "tool_use",
              "id" => "call_a",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "child-agent", "message" => "first"}
            },
            %{
              "type" => "tool_use",
              "id" => "call_b",
              "name" => "launch_agent",
              "input" => %{"agent_name" => "child-agent", "message" => "second"}
            }
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "child done"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "child done"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "Both finished."}], stop_reason: "end_turn"}
      ])

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{parent.id}")
      {:ok, pid} = SubagentProcess.start_link(subagent_id: parent.id, account_id: account.id)
      SubagentProcess.send_message(pid, "Delegate twice")

      assert_receive {:completed, %{subagent_id: parent_subagent_id}}, 10_000
      assert parent_subagent_id == parent.id

      parent_run_id = SubagentProcess.get_state(pid).run_id

      results =
        parent_run_id
        |> Runs.list_events()
        |> Enum.filter(&(&1.event_type == "tool_result" && &1.payload["name"] == "launch_agent"))

      assert length(results) == 2
      assert Enum.sort(Enum.map(results, & &1.payload["tool_call_id"])) == ["call_a", "call_b"]

      # Two children ran, and each call reports the run that actually served it.
      reported = results |> Enum.map(& &1.payload["data"]["run_id"]) |> Enum.sort()
      assert length(Enum.uniq(reported)) == 2
      assert reported == Enum.sort(run_ids_for(child))
    end
  end
end
