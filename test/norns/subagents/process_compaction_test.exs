defmodule Norns.Subagents.ProcessCompactionTest do
  @moduledoc """
  `context_policy` compaction: once an LLM response reports `compact_at` input
  tokens, the older history is folded into a summary by an LLM task the
  worker serves, and the run continues on the summary plus the last `keep`
  messages. Core stores the summary without reading it.
  """

  use Norns.DataCase, async: false

  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.Replay
  alias Norns.{Conversations, Runs}
  alias Norns.TestWorker.LLM
  alias Norns.Runtime.EventValidator

  @policy %{"compact_at" => 50, "keep" => 2}

  setup do
    account = create_account()

    subagent =
      create_subagent(account, %{
        model_config: %{"mode" => "conversation", "context_strategy" => "none", "context_policy" => @policy}
      })

    %{account: account, subagent: subagent}
  end

  defp tool_use(query, usage) do
    %{
      content: [%{"type" => "tool_use", "id" => "call_#{query}", "name" => "web_search", "input" => %{"query" => query}}],
      stop_reason: "tool_use",
      usage: usage
    }
  end

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp run_to_completion(pid, subagent, message) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = SubagentProcess.send_message(pid, message)

    receive do
      {:completed, %{run_id: ^run_id}} -> run_id
      {:error, payload} -> flunk("run failed: #{inspect(payload)}")
    after
      5_000 -> flunk("run did not complete")
    end
  end

  defp events(run_id, type), do: run_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == type))

  describe "compaction" do
    test "folds the older history into a summary and continues on it", %{account: account, subagent: subagent} do
      LLM.set_responses([
        tool_use("a", %{input_tokens: 100, output_tokens: 5}),
        text("SUMMARY: searched a"),
        text("Done.")
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      run_id = run_to_completion(pid, subagent, "Search for a")

      # The event: what was folded, what stayed, the summary as content.
      assert [compacted] = events(run_id, "context_compacted")
      assert %{"dropped" => 1, "kept" => 2, "summary" => "SUMMARY: searched a", "step" => 1} = compacted.payload
      assert %{"input_tokens" => 10, "output_tokens" => 20} = compacted.payload["usage"]
      assert compacted.payload["model"] == subagent.model

      # A checkpoint right after it carries the summary — and, being a
      # marker, the count rather than the messages.
      checkpoint = run_id |> events("checkpoint_saved") |> Enum.find(&(&1.sequence > compacted.sequence))
      assert checkpoint.payload["summary"] == "SUMMARY: searched a"
      assert checkpoint.payload["message_count"] == 2
      refute Map.has_key?(checkpoint.payload, "messages")

      # The next LLM request goes out on the kept tail plus the summary. Only
      # the first request logs its messages (the opening history).
      [first, second] = events(run_id, "llm_request")
      assert [%{"role" => "user"}] = first.payload["messages"]
      assert second.payload["summary"] == "SUMMARY: searched a"
      assert second.payload["message_count"] == 2
      refute Map.has_key?(second.payload, "messages")

      # The worker wrote the prose: the compaction call carried the def's prompt
      # and the folded history plus an instruction; the following call carried
      # the summary in the composed prompt.
      [_step1, compaction_call, step2] = LLM.calls()
      assert compaction_call.system_prompt == subagent.system_prompt
      assert compaction_call.opts == []
      assert %{"role" => "user"} = List.last(compaction_call.messages)
      assert step2.system_prompt =~ "Summary of earlier conversation: SUMMARY: searched a"

      # Tokens: the compaction call counts.
      run = Runs.get_run!(run_id)
      assert run.input_tokens == 100 + 10 + 10

      # The conversation persists the summary and the compacted history.
      {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, "default")
      assert conversation.summary == "SUMMARY: searched a"
      assert length(conversation.messages) == 3

      # The next run in the conversation starts from the summary.
      LLM.set_responses([text("Still here.")])
      run2 = run_to_completion(pid, subagent, "And now?")
      [request] = events(run2, "llm_request")
      assert request.payload["summary"] == "SUMMARY: searched a"
      assert request.payload["message_count"] == 4
    end

    test "does nothing under the threshold", %{account: account, subagent: subagent} do
      LLM.set_responses([tool_use("a", %{input_tokens: 49, output_tokens: 5}), text("Done.")])
      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      run_id = run_to_completion(pid, subagent, "Search for a")

      assert events(run_id, "context_compacted") == []
      assert length(LLM.calls()) == 2
    end

    test "continues uncompacted when the worker returns no summary", %{account: account, subagent: subagent} do
      LLM.set_responses([tool_use("a", %{input_tokens: 100, output_tokens: 5}), text(""), text("Done.")])
      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      run_id = run_to_completion(pid, subagent, "Search for a")

      assert events(run_id, "context_compacted") == []
      assert Runs.get_run!(run_id).status == "completed"
      [_first, second] = events(run_id, "llm_request")
      assert second.payload["message_count"] == 3
      assert second.payload["summary"] == nil
    end

    test "the summary can be an opaque block" do
      block = %{"$enc" => "v1", "kid" => "k", "n" => "n", "ct" => "c"}

      assert {:ok, _} =
               EventValidator.validate(%{
                 event_type: "context_compacted",
                 payload: %{"step" => 1, "dropped" => 3, "kept" => 2, "summary" => block}
               })

      assert {:ok, _} =
               EventValidator.validate(%{
                 event_type: "checkpoint_saved",
                 payload: %{"messages" => [], "step" => 1, "summary" => block}
               })

      assert {:error, _} =
               EventValidator.validate(%{
                 event_type: "context_compacted",
                 payload: %{"step" => 1, "dropped" => 3, "kept" => 2, "summary" => 42}
               })
    end
  end

  describe "replay" do
    defp append!(run, type, payload) do
      {:ok, _} = Runs.append_event(run, %{event_type: type, source: "system", payload: payload})
    end

    defp base_state(account, subagent) do
      %{
        subagent_id: subagent.id,
        account_id: account.id,
        subagent: subagent,
        subagent_def: Norns.Subagents.SubagentDef.from_subagent(subagent, tools: []),
        conversation: nil,
        messages: [],
        step: 0,
        retry_count: 0,
        run: nil,
        status: :idle,
        pending_llm_task: nil,
        pending_tool_tasks: nil,
        resume_action: nil,
        summary: nil,
        test_pid: nil
      }
    end

    test "a marker checkpoint leaves the fold alone: the history is what the events built", %{account: account, subagent: subagent} do
      {:ok, run} =
        Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

      append!(run, "run_started", %{})
      append!(run, "llm_request", %{"step" => 1, "message_count" => 1, "messages" => [%{"role" => "user", "content" => "go"}]})
      append!(run, "llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c1", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{}, "step" => 1})
      append!(run, "tool_call", %{"tool_call_id" => "c1", "name" => "web_search", "arguments" => %{}, "step" => 1})
      append!(run, "tool_result", %{"tool_call_id" => "c1", "name" => "web_search", "content" => "r1", "is_error" => false, "step" => 1})
      append!(run, "checkpoint_saved", %{"step" => 1, "message_count" => 3})
      append!(run, "llm_request", %{"step" => 2, "message_count" => 3})
      append!(run, "llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c2", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{}, "step" => 2})
      append!(run, "tool_call", %{"tool_call_id" => "c2", "name" => "web_search", "arguments" => %{}, "step" => 2})

      {:ok, rebuilt} = Replay.rebuild_state(run.id, base_state(account, subagent))

      assert [%{role: "user", content: "go"}, %{role: "assistant"}, %{role: "tool", content: "r1"}, %{role: "assistant"}] =
               rebuilt.messages

      assert rebuilt.step == 2
      assert {:resume_tools, [%{"id" => "c2"}]} = rebuilt.resume_action
    end

    test "resume starts from the opening history the first request carried, not the conversation row", %{account: account, subagent: subagent} do
      # Compaction persisted the kept tail to the row mid-run; replaying from
      # the row would drop the folded prefix a second time.
      {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, "moved-on")

      {:ok, conversation} =
        Conversations.update_conversation(conversation, %{messages: [%{"role" => "tool", "content" => "r1"}], summary: "S1"})

      {:ok, run} =
        Runs.create_run(%{
          subagent_id: subagent.id,
          account_id: account.id,
          conversation_id: conversation.id,
          trigger_type: "message",
          input: %{"user_message" => "go"},
          status: "running"
        })

      append!(run, "run_started", %{})
      append!(run, "llm_request", %{"step" => 1, "message_count" => 1, "messages" => [%{"role" => "user", "content" => "go"}]})
      append!(run, "llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c1", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{"input_tokens" => 100, "output_tokens" => 1}, "step" => 1})
      append!(run, "tool_call", %{"tool_call_id" => "c1", "name" => "web_search", "arguments" => %{}, "step" => 1})
      append!(run, "tool_result", %{"tool_call_id" => "c1", "name" => "web_search", "content" => "r1", "is_error" => false, "step" => 1})
      append!(run, "context_compacted", %{"step" => 1, "dropped" => 2, "kept" => 1, "summary" => "S1", "usage" => %{}})
      append!(run, "checkpoint_saved", %{"step" => 1, "message_count" => 1, "summary" => "S1"})
      append!(run, "llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c2", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{}, "step" => 2})
      append!(run, "tool_call", %{"tool_call_id" => "c2", "name" => "web_search", "arguments" => %{}, "step" => 2})

      {:ok, rebuilt} = Replay.rebuild_state(run.id, base_state(account, subagent))

      assert rebuilt.summary == "S1"
      assert [%{role: "tool", content: "r1"}, %{role: "assistant"}] = rebuilt.messages
      assert {:resume_tools, [%{"id" => "c2"}]} = rebuilt.resume_action
    end

    test "a context_compacted event drops the folded prefix and restores the summary", %{account: account, subagent: subagent} do
      {:ok, run} =
        Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

      append!(run, "run_started", %{})
      append!(run, "llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c1", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{"input_tokens" => 100, "output_tokens" => 1}, "step" => 1})
      append!(run, "tool_call", %{"tool_call_id" => "c1", "name" => "web_search", "arguments" => %{}, "step" => 1})
      append!(run, "tool_result", %{"tool_call_id" => "c1", "name" => "web_search", "content" => "r1", "is_error" => false, "step" => 1})
      append!(run, "context_compacted", %{"step" => 1, "dropped" => 2, "kept" => 1, "summary" => "S1", "usage" => %{"input_tokens" => 7, "output_tokens" => 3}})
      # crashed before the post-compaction checkpoint landed
      append!(run, "llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c2", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{"input_tokens" => 10, "output_tokens" => 1}, "step" => 2})
      append!(run, "tool_call", %{"tool_call_id" => "c2", "name" => "web_search", "arguments" => %{}, "step" => 2})

      {:ok, rebuilt} = Replay.rebuild_state(run.id, base_state(account, subagent))

      assert rebuilt.summary == "S1"
      assert [%{role: "tool", content: "r1"}, %{role: "assistant"}] = rebuilt.messages
      assert {:resume_tools, [%{"id" => "c2"}]} = rebuilt.resume_action
      assert rebuilt.input_tokens == 117
    end

    test "a checkpoint restores the summary it carries", %{account: account, subagent: subagent} do
      {:ok, run} =
        Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

      append!(run, "run_started", %{})
      append!(run, "checkpoint_saved", %{"messages" => [%{"role" => "user", "content" => "tail"}], "step" => 3, "summary" => "S2"})
      append!(run, "llm_response", %{"content" => "ok", "finish_reason" => "stop", "usage" => %{}, "step" => 4})

      {:ok, rebuilt} = Replay.rebuild_state(run.id, base_state(account, subagent))
      assert rebuilt.summary == "S2"
      assert [%{role: "user", content: "tail"}, %{role: "assistant", content: "ok"}] = rebuilt.messages
    end
  end
end
