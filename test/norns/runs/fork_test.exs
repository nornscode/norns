defmodule Norns.Runs.ForkTest do
  @moduledoc """
  Fork: a new run on the parent's history up to a step, in a fresh
  conversation, optionally with a new message or a def override.
  """

  use Norns.DataCase, async: false

  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.{Conversations, Runs}
  alias Norns.TestWorker.LLM
  alias Norns.Runs.Fork

  setup do
    account = create_account()
    subagent = create_subagent(account, %{model_config: %{"mode" => "conversation"}})
    %{account: account, subagent: subagent}
  end

  defp tool_use(query) do
    %{
      content: [%{"type" => "tool_use", "id" => "call_#{query}", "name" => "web_search", "input" => %{"query" => query}}],
      stop_reason: "tool_use"
    }
  end

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp await_completion(run_id) do
    receive do
      {:completed, %{run_id: ^run_id}} -> :ok
      {:error, %{run_id: ^run_id} = payload} -> flunk("run failed: #{inspect(payload)}")
    after
      5_000 -> flunk("run #{run_id} did not complete")
    end
  end

  # A parent run with two tool steps and a final answer.
  defp parent_run(account, subagent) do
    LLM.set_responses([tool_use("a"), tool_use("b"), text("Parent done.")])
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = SubagentProcess.send_message(pid, "Search a then b")
    await_completion(run_id)
    Runs.get_run!(run_id)
  end

  test "forks from a step in a fresh conversation and runs to completion", %{account: account, subagent: subagent} do
    parent = parent_run(account, subagent)
    LLM.set_responses([text("Forked answer.")])

    assert {:ok, %{run: fork, subagent: fork_subagent}} = Fork.fork(parent, step: 1)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{fork_subagent.id}")
    await_completion(fork.id)

    assert fork_subagent.id == subagent.id
    assert fork.trigger_type == "fork"
    assert fork.input == %{"user_message" => "", "fork" => %{"run_id" => parent.id, "step" => 1}}
    assert fork.conversation_id != parent.conversation_id
    assert fork.gard_id == parent.gard_id

    # The first checkpoint is the parent's history after step 1: user, the
    # first tool call, and its result.
    [_started, checkpoint | _] = Runs.list_events(fork.id)
    assert checkpoint.event_type == "checkpoint_saved"
    assert [%{"role" => "user"}, %{"role" => "assistant", "tool_calls" => [%{"id" => "call_a"}]}, %{"role" => "tool", "tool_call_id" => "call_a"}] =
             checkpoint.payload["messages"]

    # The fork's LLM call saw exactly that history.
    [call] = LLM.calls()
    assert length(call.messages) == 3

    assert Runs.get_run!(fork.id).status == "completed"
    assert Runs.get_run!(fork.id).output == "Forked answer."

    # The parent's conversation is untouched.
    parent_conversation = Conversations.get_conversation!(parent.conversation_id)
    assert length(parent_conversation.messages) == 6
  end

  test "appends a new message and honours overrides on a variant agent", %{account: account, subagent: subagent} do
    parent = parent_run(account, subagent)
    LLM.set_responses([text("Variant answer.")])

    assert {:ok, %{run: fork, subagent: variant}} =
             Fork.fork(parent, step: 2, message: "Try it differently", system_prompt: "Be terse.", model: "claude-opus-5")

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{variant.id}")
    await_completion(fork.id)

    refute variant.id == subagent.id
    assert variant.system_prompt == "Be terse."
    assert variant.model == "claude-opus-5"
    assert variant.model_config == subagent.model_config
    assert String.starts_with?(variant.name, subagent.name <> "-fork-")
    assert fork.subagent_id == variant.id
    assert fork.input["user_message"] == "Try it differently"
    assert fork.input["fork"] == %{"run_id" => parent.id, "step" => 2, "system_prompt" => "Be terse.", "model" => "claude-opus-5"}

    [call] = LLM.calls()
    assert call.model == "claude-opus-5"
    assert call.system_prompt =~ "Be terse."
    assert %{"role" => "user"} = List.last(call.messages)
    # user, a, result, b, result, new message
    assert length(call.messages) == 6
  end

  test "step 0 forks from the original message alone", %{account: account, subagent: subagent} do
    parent = parent_run(account, subagent)
    LLM.set_responses([text("From scratch.")])

    assert {:ok, %{run: fork, subagent: _}} = Fork.fork(parent, step: "0")
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    await_completion(fork.id)

    [call] = LLM.calls()
    assert [%{"role" => "user"}] = call.messages
  end

  test "rejects a step beyond the log or malformed", %{account: account, subagent: subagent} do
    parent = parent_run(account, subagent)
    assert {:error, {:invalid, msg}} = Fork.fork(parent, step: 99)
    assert msg =~ "beyond the run's last step (3)"
    assert {:error, {:invalid, _}} = Fork.fork(parent, step: "one")
    assert {:error, {:invalid, _}} = Fork.fork(parent, step: -1)
    assert {:error, {:invalid, _}} = Fork.fork(parent, step: 1, message: 42)
  end

  test "drops an assistant turn whose tool calls were never answered", %{account: account, subagent: subagent} do
    {:ok, run} =
      Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "failed"})

    append = fn type, payload -> {:ok, _} = Runs.append_event(run, %{event_type: type, source: "system", payload: payload}) end
    append.("run_started", %{})
    append.("llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c1", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{}, "step" => 1})
    append.("tool_call", %{"tool_call_id" => "c1", "name" => "web_search", "arguments" => %{}, "step" => 1})
    append.("tool_result", %{"tool_call_id" => "c1", "name" => "web_search", "content" => "r1", "is_error" => false, "step" => 1})
    append.("context_compacted", %{"step" => 1, "dropped" => 1, "kept" => 2, "summary" => "S"})
    append.("llm_response", %{"content" => "", "tool_calls" => [%{"id" => "c2", "name" => "web_search", "arguments" => %{}}], "finish_reason" => "tool_call", "usage" => %{}, "step" => 2})
    append.("tool_call", %{"tool_call_id" => "c2", "name" => "web_search", "arguments" => %{}, "step" => 2})

    LLM.set_responses([text("Recovered.")])
    assert {:ok, %{run: fork, subagent: _}} = Fork.fork(Runs.get_run!(run.id), step: 2)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    await_completion(fork.id)

    [_started, checkpoint | _] = Runs.list_events(fork.id)
    assert [%{"role" => "assistant"}, %{"role" => "tool", "content" => "r1"}] = checkpoint.payload["messages"]
    assert checkpoint.payload["summary"] == "S"

    [call] = LLM.calls()
    assert call.system_prompt =~ "Summary of earlier conversation: S"
  end

  describe "the recovery sweep at the fork's boundary (PR #217 review, finding 6)" do
    test "a sweep that starts the fork first is the fork running, not a failure", %{account: account, subagent: subagent} do
      parent = parent_run(account, subagent)
      LLM.set_responses([text("Forked answer.")])

      # The sweep runs the moment the fork is published, before the fork
      # starts its own process.
      sweep = fn run ->
        assert [{"checkpoint_saved", _}, {"run_started", _}] =
                 Runs.list_events(run.id) |> Enum.map(&{&1.event_type, &1.id}) |> Enum.sort()

        Norns.Workers.ResumeSubagents.resume_orphans()
      end

      assert {:ok, %{run: fork}} = Fork.fork(parent, step: 1, after_publish: sweep)
      await_completion(fork.id)

      # One process ran it, on the fork's history.
      [call] = LLM.calls()
      assert length(call.messages) == 3
      assert Runs.get_run!(fork.id).output == "Forked answer."
      assert Enum.count(Runs.list_events(fork.id), &(&1.event_type == "llm_request")) == 1
    end
  end

  describe "fork conversation keys (PR #217 review, finding 8)" do
    test "a fork never lands in an existing conversation, whatever this VM's counter says", %{account: account, subagent: subagent} do
      parent = parent_run(account, subagent)
      next = System.unique_integer([:positive])

      # Conversations an earlier boot's forks left, with keys the counter of
      # this one will hand out again.
      existing =
        for n <- (next + 1)..(next + 50) do
          {:ok, c} =
            Conversations.create_conversation(%{
              subagent_id: subagent.id,
              account_id: account.id,
              key: "fork_#{parent.id}_#{n}",
              messages: [%{"role" => "user", "content" => "earlier fork #{n}"}]
            })

          c
        end

      LLM.set_responses([text("Forked answer.")])
      assert {:ok, %{run: fork}} = Fork.fork(parent, step: 1)
      await_completion(fork.id)

      key = Conversations.get_conversation!(fork.conversation_id).key
      assert key =~ ~r/^fork_#{parent.id}_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
      refute fork.conversation_id in Enum.map(existing, & &1.id)

      for c <- existing do
        assert Conversations.get_conversation!(c.id).messages == c.messages
      end
    end
  end
end
