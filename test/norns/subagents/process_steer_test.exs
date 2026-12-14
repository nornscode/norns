defmodule Norns.Subagents.ProcessSteerTest do
  @moduledoc """
  Input policy `steer` (and `interrupt`): a person's message that lands on a
  conversation already working supersedes the run under way instead of
  waiting behind it; a burst of messages becomes one run; and nothing a
  superseded run says is delivered.
  """
  use Norns.DataCase, async: false

  alias Norns.{Conversations, Runs}
  alias Norns.Runs.RunWebhooks
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  @debounce 150

  setup do
    Norns.RunWebhookStub.install()
    account = create_account()

    subagent =
      create_subagent(account, %{model_config: %{"input_policy" => "steer", "debounce_ms" => @debounce}})

    test = self()

    gate = %Tool{
      name: "gate",
      description: "waits for the test",
      input_schema: %{},
      handler: fn _ ->
        send(test, {:gate_open, self()})

        receive do
          :go -> {:ok, "gate done"}
        after
          10_000 -> {:error, "never released"}
        end
      end
    }

    {:ok, worker} = Norns.TestWorker.start_link(account: account.id, name: nil, tools: [gate])

    on_exit(fn ->
      try do
        GenServer.stop(worker)
      catch
        :exit, _ -> :ok
      end
    end)

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  defp start(%{account: account, subagent: subagent}, opts \\ []) do
    {:ok, pid} =
      SubagentProcess.start_link(
        Keyword.merge([subagent_id: subagent.id, account_id: account.id, conversation_key: "chat"], opts)
      )

    pid
  end

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp gate_call,
    do: %{content: [%{"type" => "tool_use", "id" => "call_1", "name" => "gate", "input" => %{}}], stop_reason: "tool_use"}

  defp held_llm do
    assert_receive {:llm_held, llm}, 5000
    llm
  end

  defp conversation_messages(pid) do
    Conversations.get_conversation!(SubagentProcess.get_state(pid).conversation_id).messages
    |> Enum.map(fn m -> {m["role"], m["content"]} end)
  end

  test "a burst of messages becomes one run", %{subagent: subagent} = ctx do
    pid = start(ctx)
    LLM.set_responses([text("Here's the plan for all three.")])

    {:ok, run_id} = SubagentProcess.send_message(pid, "plan my week")
    assert {:ok, ^run_id} = SubagentProcess.send_message(pid, "gym on tuesday")
    assert {:ok, ^run_id} = SubagentProcess.send_message(pid, "and dinner with sam")
    assert SubagentProcess.get_state(pid).status == :debouncing

    assert_receive {:completed, %{run_id: ^run_id}}, 5000

    assert [_] = Runs.list_runs(subagent.id)
    assert [_one_call] = LLM.calls()

    assert [
             {"user", "plan my week"},
             {"user", "gym on tuesday"},
             {"user", "and dinner with sam"},
             {"assistant", "Here's the plan for all three."}
           ] = conversation_messages(pid)
  end

  test "a message mid-run supersedes it and restarts with everything unanswered", ctx do
    pid = start(ctx)
    LLM.set_responses([{:hold, self()}, text("Paris: 14C and sunny.")])

    {:ok, first} = SubagentProcess.send_message(pid, "what's the weather")
    llm = held_llm()

    assert {:ok, second} = SubagentProcess.send_message(pid, "in paris")
    assert second != first

    assert_receive {:superseded, %{run_id: ^first, superseded_by_run_id: ^second, input_policy: :steer}}, 5000
    assert_receive {:completed, %{run_id: ^second, output: "Paris: 14C and sunny."}}, 5000

    old = Runs.get_run!(first)
    assert old.status == "superseded"
    assert old.superseded_by_run_id == second
    assert Runs.get_run!(second).input["supersedes_run_id"] == first

    assert [
             {"user", "what's the weather"},
             {"user", "in paris"},
             {"assistant", "Paris: 14C and sunny."}
           ] = conversation_messages(pid)

    # The new run's one LLM call saw both messages.
    [_held, call] = LLM.calls()
    said = call.messages |> Enum.filter(&(&1["role"] == "user")) |> Enum.map(& &1["content"]) |> inspect()
    assert said =~ "what's the weather" and said =~ "in paris"

    send(llm, {:release, text("stale")})
  end

  test "a superseded run that finishes late is never delivered", %{account: account} = ctx do
    {:ok, _} = RunWebhooks.create_run_webhook(%{account_id: account.id, url: "https://app.example.com/norns"})
    pid = start(ctx)
    LLM.set_responses([{:hold, self()}, text("fresh answer")])

    {:ok, first} = SubagentProcess.send_message(pid, "draft a tweet")
    llm = held_llm()
    {:ok, second} = SubagentProcess.send_message(pid, "make it shorter")
    assert_receive {:completed, %{run_id: ^second}}, 5000

    # The first run's LLM call comes back after all, with a finished reply.
    send(llm, {:release, text("A long stale tweet")})

    refute_receive {:completed, %{run_id: ^first}}, 500
    refute_receive {:llm_response, %{run_id: ^first}}, 10

    old = Runs.get_run!(first)
    assert old.status == "superseded"
    assert old.output == nil
    # Paid for, so counted once, on the run that asked.
    assert {old.input_tokens, old.output_tokens} == {10, 20}
    late = Runs.list_events(first) |> Enum.find(&(&1.event_type == "llm_response"))
    assert late.payload["superseded"] == true

    refute Enum.any?(conversation_messages(pid), &match?({"assistant", "A long stale tweet"}, &1))

    deliveries = collect_webhooks()
    assert {"run.superseded", %{"run_id" => ^first, "superseded_by_run_id" => ^second, "status" => "superseded"}} =
             Enum.find(deliveries, &match?({"run.superseded", _}, &1))

    assert Enum.any?(deliveries, &match?({"run.completed", %{"run_id" => ^second}}, &1))
    refute Enum.any?(deliveries, &match?({_, %{"run_id" => ^first, "status" => "completed"}}, &1))
  end

  test "a steer waits for the tool call under way instead of cutting it off", ctx do
    pid = start(ctx)
    LLM.set_responses([gate_call(), text("Done, and noted the change.")])

    {:ok, first} = SubagentProcess.send_message(pid, "book the table")
    assert_receive {:gate_open, tool}, 5000

    # Taken in for now: the booking is out with a worker.
    assert {:ok, ^first} = SubagentProcess.send_message(pid, "actually make it 8pm")
    refute_receive {:superseded, _}, 200

    send(tool, :go)
    assert_receive {:superseded, %{run_id: ^first, superseded_by_run_id: second}}, 5000
    assert_receive {:completed, %{run_id: ^second}}, 5000

    assert [
             {"user", "book the table"},
             {"assistant", _},
             {"tool", "gate done"},
             {"user", "actually make it 8pm"},
             {"assistant", "Done, and noted the change."}
           ] = conversation_messages(pid)

    tool_result = Runs.list_events(first) |> Enum.find(&(&1.event_type == "tool_result"))
    assert tool_result.payload["is_error"] == false
  end

  test "when the supersede fails, the message falls back to queue", %{subagent: subagent} = ctx do
    pid = start(ctx, test_pid: self())
    LLM.set_responses([{:hold, self()}, text("Answer to the first."), text("Answer to the second.")])

    {:ok, first} = SubagentProcess.send_message(pid, "first question")
    llm = held_llm()

    reply = Task.async(fn -> SubagentProcess.send_message(pid, "second question") end)
    assert_receive {:runtime_hook, :supersede, %{run_id: ^first}}, 5000
    send(pid, {:runtime_hook_reply, :supersede, {:fail, "worker refused the cancel"}})

    # Queued into the run under way, not a new run.
    assert {:ok, ^first} = Task.await(reply)
    refute_receive {:superseded, _}, 100

    send(llm, {:release, text("Answer to the first.")})
    assert_receive {:completed, %{run_id: ^first}}, 5000
    assert_receive {:completed, %{run_id: second}}, 5000

    assert Runs.get_run!(first).status == "completed"
    assert Runs.get_run!(second).input["user_message"] == "second question"
    assert [_, _] = Runs.list_runs(subagent.id)

    failed = Runs.list_events(first) |> Enum.find(&(&1.event_type == "supersede_failed"))
    assert failed.payload["reason"] == "worker refused the cancel"
    assert failed.payload["input_policy"] == "steer"
  end

  test "interrupt stops the run and starts nothing", %{subagent: subagent} = ctx do
    pid = start(ctx)
    LLM.set_responses([{:hold, self()}])

    {:ok, first} = SubagentProcess.send_message(pid, "write me an essay")
    llm = held_llm()

    assert {:ok, ^first} = SubagentProcess.send_message(pid, "stop", input_policy: "interrupt")
    assert_receive {:superseded, %{run_id: ^first, superseded_by_run_id: nil, input_policy: :interrupt}}, 5000

    send(llm, {:release, text("An essay nobody wants")})
    refute_receive {:completed, _}, 300

    assert [_] = Runs.list_runs(subagent.id)
    assert SubagentProcess.get_state(pid).status == :idle
    assert [{"user", "write me an essay"}, {"user", "stop"}] = conversation_messages(pid)
  end

  test "launches and triggers are never steered", ctx do
    pid = start(ctx)
    LLM.set_responses([{:hold, self()}, text("done")])

    {:ok, _} = SubagentProcess.send_message(pid, "work")
    llm = held_llm()

    assert {:error, :busy} = SubagentProcess.send_message(pid, "[scheduled] brief", trigger_type: "schedule")
    refute_receive {:superseded, _}, 100

    send(llm, {:release, text("done")})
    assert_receive {:completed, _}, 5000
  end

  test "queue stays the default: a busy run refuses, with no debounce", %{account: account} do
    subagent = create_subagent(account)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    pid = start(%{account: account, subagent: subagent})
    LLM.set_responses([{:hold, self()}, text("done")])

    {:ok, _} = SubagentProcess.send_message(pid, "work")
    llm = held_llm()
    assert {:error, :busy} = SubagentProcess.send_message(pid, "more")

    send(llm, {:release, text("done")})
    assert_receive {:completed, _}, 5000
  end

  defp collect_webhooks(acc \\ []) do
    receive do
      {:run_webhook, %{event: event, body: body}} -> collect_webhooks([{event, Jason.decode!(body)} | acc])
    after
      500 -> Enum.reverse(acc)
    end
  end
end
