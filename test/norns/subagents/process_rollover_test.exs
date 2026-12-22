defmodule Norns.Subagents.ProcessRolloverTest do
  @moduledoc """
  A goal's `rollover_at`: a run that starts in a conversation carrying that
  many estimated tokens starts over from the goal and its note, with only the
  last few messages, beginning at a user turn.
  """

  use Norns.DataCase, async: false

  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.{Conversations, Goals, Runs}
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account, %{model_config: %{"mode" => "conversation", "context_strategy" => "none"}})
    %{account: account, subagent: subagent}
  end

  defp goal(account, subagent, rollover_at) do
    {:ok, goal} =
      Goals.create_goal(account.id, subagent, %{"title" => "Zero vulns", "target" => "Count is 0", "rollover_at" => rollover_at})

    {:ok, _} = Goals.update_goal(goal, %{"status_note" => "OPEN: none"})
    goal
  end

  # Twelve old turns: a person's message, a tool call and its result, an answer.
  defp seed_history(account, subagent) do
    big = String.duplicate("x", 400)

    messages =
      Enum.flat_map(1..3, fn i ->
        [
          %{"role" => "user", "content" => "scan #{i} #{big}"},
          %{"role" => "assistant", "content" => [%{"type" => "tool_use", "id" => "c#{i}", "name" => "scan", "input" => %{}}]},
          %{"role" => "tool", "tool_call_id" => "c#{i}", "name" => "scan", "content" => "Total: #{i} #{big}"},
          %{"role" => "assistant", "content" => "count #{i}"}
        ]
      end)

    {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, "default")
    {:ok, _} = Conversations.update_conversation(conversation, %{messages: messages})
    messages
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

  test "a long standing thread starts over from the note and the last turns", %{account: account, subagent: subagent} do
    goal(account, subagent, 200)
    seed_history(account, subagent)
    LLM.set_responses([text("Done.")])

    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    run_id = run_to_completion(pid, subagent, "[scheduled] vulns scan")

    assert [rolled] = events(run_id, "context_rolled_over")
    # The last 6 are scan 2's result and answer, then scan 3 whole; the tail
    # starts at scan 3's user turn, so 4 are kept.
    assert %{"dropped" => 8, "kept" => 4, "rollover_at" => 200} = rolled.payload
    assert rolled.payload["tokens"] >= 200

    # The first request carries the kept tail plus the new message, and the
    # goal's note in the envelope.
    [call] = LLM.calls()
    assert [%{"role" => "user", "content" => "scan 3" <> _} | _] = call.messages
    assert length(call.messages) == 5
    [request] = events(run_id, "llm_request")
    assert request.payload["message_count"] == 5

    # The conversation keeps the trimmed history.
    {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, "default")
    assert length(conversation.messages) == 6
  end

  test "under the threshold, or with rollover off, the history rides along", %{account: account, subagent: subagent} do
    g = goal(account, subagent, 0)
    seed_history(account, subagent)
    LLM.set_responses([text("Done.")])
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    run_id = run_to_completion(pid, subagent, "hello")
    assert events(run_id, "context_rolled_over") == []
    assert length(hd(LLM.calls()).messages) == 13

    {:ok, _} = Goals.update_goal(g, %{"rollover_at" => 1_000_000})
    LLM.set_responses([text("Done.")])
    run2 = run_to_completion(pid, subagent, "again")
    assert events(run2, "context_rolled_over") == []
  end

  test "judges by the provider's count of the last call, not only the guess", %{account: account, subagent: subagent} do
    goal(account, subagent, 2_000)
    seed_history(account, subagent)
    LLM.set_responses([Map.put(text("First."), :usage, %{input_tokens: 2_500, output_tokens: 5})])
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    run1 = run_to_completion(pid, subagent, "hi")
    # The messages guess well under 2,000 tokens.
    assert events(run1, "context_rolled_over") == []

    {:ok, conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, "default")
    assert conversation.token_estimate == 2_500

    # A fresh process (a deploy) reads the count off the conversation: the
    # last call carried 2,500 (prompt, tools, summary), so this run starts over.
    GenServer.stop(pid)
    {:ok, pid2} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    LLM.set_responses([text("Second.")])
    run2 = run_to_completion(pid2, subagent, "again")
    assert [rolled] = events(run2, "context_rolled_over")
    assert %{"tokens" => 2_500, "kept" => 6, "dropped" => 8} = rolled.payload
  end

  test "nothing to drop, no rollover", %{account: account, subagent: subagent} do
    goal(account, subagent, 300)
    LLM.set_responses([Map.put(text("First."), :usage, %{input_tokens: 500, output_tokens: 5})])
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    _ = run_to_completion(pid, subagent, "hi")
    LLM.set_responses([text("Second.")])
    run2 = run_to_completion(pid, subagent, "again")
    assert events(run2, "context_rolled_over") == []
  end

  test "no goal, no rollover", %{account: account, subagent: subagent} do
    seed_history(account, subagent)
    LLM.set_responses([text("Done.")])
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    run_id = run_to_completion(pid, subagent, "hello")
    assert events(run_id, "context_rolled_over") == []
  end
end
