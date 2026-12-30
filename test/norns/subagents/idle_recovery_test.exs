defmodule Norns.Subagents.IdleRecoveryTest do
  @moduledoc """
  Idle eviction (guarantee 7) beside recovery (guarantee 3): an idle stop
  is deliberate and nothing resumes it; a death is recovery's, and the
  answer the dead process missed is told apart from a handed-off one.
  """
  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.{LateUsage, Registry}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    previous = Application.get_env(:norns, SubagentProcess)
    Application.put_env(:norns, SubagentProcess, idle_check_ms: 30, idle_stop_ms: 150)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:norns, SubagentProcess, previous),
        else: Application.delete_env(:norns, SubagentProcess)
    end)

    account = create_account()
    subagent = create_subagent(account)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  defp text(t, usage), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn", usage: usage}

  defp pid_of(account, subagent, key) do
    {:ok, pid} = Registry.lookup(account.id, subagent.id, key)
    pid
  end

  test "an idle stop is not recovered, and the next message carries the history", %{account: account, subagent: subagent} do
    LLM.set_responses([text("first answer", %{input_tokens: 2, output_tokens: 2}), text("second answer", %{input_tokens: 3, output_tokens: 3})])
    {:ok, first} = Registry.send_message(account.id, subagent.id, "first question", conversation_key: "i")
    assert_receive {:completed, %{run_id: ^first}}, 5000

    pid = pid_of(account, subagent, "i")
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000

    # Longer than every recovery backoff in test config.
    Process.sleep(300)
    assert Registry.lookup(account.id, subagent.id, "i") == :error
    assert Registry.run_holder(first) == :error
    assert [%{status: "completed"}] = Runs.list_runs(subagent.id)

    {:ok, second} = Registry.send_message(account.id, subagent.id, "second question", conversation_key: "i")
    assert_receive {:completed, %{run_id: ^second}}, 5000
    said = LLM.calls() |> List.last() |> Map.fetch!(:messages) |> inspect()
    assert said =~ "first question" and said =~ "first answer"
    assert {Runs.get_run!(first).input_tokens, Runs.get_run!(second).input_tokens} == {2, 3}
  end

  test "a death with a call out is recovered; the missed answer is warned about, not logged or handed off", %{account: account, subagent: subagent} do
    LLM.set_responses([{:hold, self()}, text("after recovery", %{input_tokens: 3, output_tokens: 3})])
    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "go", conversation_key: "d")
    assert_receive {:llm_held, llm}, 5000

    pid = pid_of(account, subagent, "d")
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert_receive {:completed, %{run_id: ^run_id}}, 5000
        send(llm, {:release, text("missed", %{input_tokens: 5, output_tokens: 5})})
        Process.sleep(200)
      end)

    assert log =~ "arrived after its subagent process died"
    assert LateUsage.waiting() == []
    run = Runs.get_run!(run_id)
    assert run.status == "completed"
    # The missed call's 5 are the documented gap; nothing counts them twice.
    assert {run.input_tokens, run.output_tokens} == {3, 3}
    assert Enum.filter(Runs.list_events(run_id), &(&1.payload["late"] != nil)) == []
  end

  test "a cancelled call answering after an idle stop is logged once, and nothing resumes the run", %{account: account, subagent: subagent} do
    LLM.set_responses([{:hold, self()}])
    {:ok, run_id} = Registry.send_message(account.id, subagent.id, "one", conversation_key: "c")
    assert_receive {:llm_held, llm}, 5000
    pid = pid_of(account, subagent, "c")
    :ok = SubagentProcess.cancel(pid, run_id)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000

    send(llm, {:release, text("late", %{input_tokens: 10, output_tokens: 1})})
    Enum.find_value(1..100, fn _ -> LateUsage.waiting() == [] || (Process.sleep(10) && nil) end)
    Process.sleep(50)

    run = Runs.get_run!(run_id)
    assert {run.input_tokens, run.output_tokens} == {10, 1}
    assert [_] = Enum.filter(Runs.list_events(run_id), &(&1.payload["late"] == "cancelled"))
    assert Registry.lookup(account.id, subagent.id, "c") == :error
  end
end
