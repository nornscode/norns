defmodule Norns.Subagents.ProcessHandoverTest do
  @moduledoc """
  A steer's handover (`Process.supersede/4`) commits whole or not at all:
  the old run's end, the successor and every message it carries. A failure
  before the commit leaves the process as it was; a death after it loses
  no message the process had taken in (PR #217 review, finding 3).
  """
  use Norns.DataCase, async: false

  alias Norns.{Conversations, Runs}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  setup do
    account = create_account()
    subagent = create_subagent(account, %{model_config: %{"input_policy" => "steer", "debounce_ms" => 0}})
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

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp gate_call,
    do: %{content: [%{"type" => "tool_use", "id" => "call_1", "name" => "gate", "input" => %{}}], stop_reason: "tool_use"}

  # Supervised and watched, like any conversation's process.
  defp start(ctx, hooks) do
    {:ok, pid} = Registry.start_conversation(ctx.subagent.id, ctx.account.id, "chat", test_pid: self(), test_hooks: hooks)
    pid
  end

  defp history(conversation_id) do
    Conversations.get_conversation!(conversation_id).messages |> Enum.map(&{&1["role"], &1["content"]})
  end

  test "a handover that fails at its commit changes nothing: the old run goes on, its timer armed", ctx do
    pid = start(ctx, [:supersede_commit])
    LLM.set_responses([{:hold, self()}, text("Answer to the first."), text("Answer to the second.")])

    {:ok, first} = SubagentProcess.send_message(pid, "first question")
    assert_receive {:llm_held, llm}, 5000
    before = :sys.get_state(pid)
    assert before.task_timer
    conversation_id = before.conversation.id
    history_before = history(conversation_id)

    reply = Task.async(fn -> SubagentProcess.send_message(pid, "second question") end)
    # Past the precheck, inside the transaction, with everything written.
    assert_receive {:runtime_hook, :supersede_commit, %{run_id: ^first}}, 5000
    send(pid, {:runtime_hook_reply, :supersede_commit, {:fail, "forced rollback"}})
    assert {:ok, ^first} = Task.await(reply)

    after_fail = :sys.get_state(pid)
    assert after_fail.run.id == first
    assert after_fail.status == :awaiting_llm
    assert after_fail.pending_llm_task == before.pending_llm_task
    assert after_fail.task_timer == before.task_timer
    assert is_integer(Process.read_timer(after_fail.task_timer))
    assert Registry.run_holder(first) == {:ok, pid}
    assert history(conversation_id) == history_before
    assert Runs.get_run!(first).status == "running"
    assert [_] = Runs.list_runs(ctx.subagent.id)
    refute "run_superseded" in Enum.map(Runs.list_events(first), & &1.event_type)

    # The old run's LLM call is still the one it waits on.
    send(llm, {:release, text("Answer to the first.")})
    assert_receive {:completed, %{run_id: ^first}}, 5000
    assert_receive {:completed, %{run_id: second}}, 5000
    assert Runs.get_run!(first).status == "completed"
    assert Runs.get_run!(second).input["user_message"] == "second question"

    failed = Runs.list_events(first) |> Enum.find(&(&1.event_type == "supersede_failed"))
    assert failed.payload["reason"] == "forced rollback"
  end

  test "a death right after the commit loses none of the messages taken in while tools ran", ctx do
    pid = start(ctx, [:supersede_committed])
    LLM.set_responses([gate_call(), text("Booked for four at 8pm.")])

    {:ok, first} = SubagentProcess.send_message(pid, "book the table")
    assert_receive {:gate_open, tool}, 5000

    # Two steers while the booking is out with a worker: both taken in.
    assert {:ok, ^first} = SubagentProcess.send_message(pid, "actually make it 8pm")
    assert {:ok, ^first} = SubagentProcess.send_message(pid, "and for four people")

    ref = Process.monitor(pid)
    send(tool, :go)
    assert_receive {:runtime_hook, :supersede_committed, %{run_id: ^first, successor_id: second}}, 5000
    send(pid, {:runtime_hook_reply, :supersede_committed, :crash})
    assert_receive {:DOWN, ^ref, :process, ^pid, {:test_crash, :supersede_committed}}, 2000

    # Recovery takes the successor up from its log.
    assert_receive {:completed, %{run_id: ^second, output: "Booked for four at 8pm."}}, 5000

    assert Runs.get_run!(first).status == "superseded"
    assert Runs.get_run!(first).superseded_by_run_id == second
    assert Runs.get_run!(second).status == "completed"
    assert [_, _] = Runs.list_runs(ctx.subagent.id)

    said =
      Runs.list_events(second)
      |> Enum.filter(&(&1.event_type == "user_message"))
      |> Enum.map(& &1.payload["content"])

    assert said == ["and for four people"]
    assert Runs.get_run!(second).input["user_message"] == "actually make it 8pm"

    # The successor's model turn saw both.
    users = for {"user", c} <- history(Runs.get_run!(second).conversation_id), do: c
    assert users == ["book the table", "actually make it 8pm", "and for four people"]
  end

  describe "with late usage (merged from main)" do
    test "a rolled-back handover leaves the call in flight live: its answer is the run's, not late", ctx do
      pid = start(ctx, [:supersede_commit])
      LLM.set_responses([{:hold, self()}, text("second answer")])

      {:ok, first} = SubagentProcess.send_message(pid, "first question")
      assert_receive {:llm_held, llm}, 5000

      reply = Task.async(fn -> SubagentProcess.send_message(pid, "second question") end)
      assert_receive {:runtime_hook, :supersede_commit, _}, 5000
      send(pid, {:runtime_hook_reply, :supersede_commit, {:fail, "forced rollback"}})
      assert {:ok, ^first} = Task.await(reply)
      assert :sys.get_state(pid).abandoned_llm == %{}

      send(llm, {:release, text("Answer to the first.")})
      assert_receive {:completed, %{run_id: ^first, output: "Answer to the first."}}, 5000

      responses = Runs.list_events(first) |> Enum.filter(&(&1.event_type == "llm_response"))
      assert Enum.all?(responses, &is_nil(&1.payload["late"]))
    end

    test "a committed handover logs the old call's answer once on the old run, as late usage", ctx do
      pid = start(ctx, [])
      LLM.set_responses([{:hold, self()}, text("Steered.")])

      {:ok, first} = SubagentProcess.send_message(pid, "first question")
      assert_receive {:llm_held, llm}, 5000
      {:ok, second} = SubagentProcess.send_message(pid, "actually this")
      assert_receive {:completed, %{run_id: ^second}}, 5000

      send(llm, {:release, text("never delivered")})
      Process.sleep(200)

      late = Runs.list_events(first) |> Enum.filter(&(&1.event_type == "llm_response"))
      assert [%{payload: %{"late" => "superseded", "superseded" => true, "content" => ""}}] = late
      assert Enum.all?(Runs.list_events(second), &(&1.payload["late"] == nil))
      refute_received {:completed, %{run_id: ^first}}
    end
  end
end
