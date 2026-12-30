defmodule Norns.FaultInjection.ProcessDeathTest do
  @moduledoc """
  Reliability contract § 3, accepted work survives process death: the parts
  that hold on the baseline. Each scenario kills processes for real, then
  runs boot-time recovery, and checks the original question, timer and
  child through the public API and the external ledger.

  The failing half (a single subagent killed while the node stays up) is in
  `baseline_probes_test.exs`.
  """

  use Norns.DataCase, async: false

  import Norns.FaultInjection
  alias Norns.FaultInjection.{Ledger, Script}

  setup do
    setup_env()
  end

  test "a parked question survives a core restart and its answer resumes the run once", fi do
    Script.push(fi.script, [
      Script.ask("ask_1", "Approve the transfer?"),
      Script.text("transfer approved")
    ])

    start_worker(fi)

    run_id = send_message(fi, "move the money", "c-park")
    wait_status(run_id, "waiting")

    restart_core(fi)
    start_worker(fi)
    recovery_ms = resume(fi)
    wait_until(fn -> subagent_pid(fi, "c-park") end)
    ready_ms = recovery_ms + measure(fn -> wait_until(fn -> reply_ready?(fi, "c-park") end) end)

    assert {202, _} = reply(fi, run_id, "yes")
    run = wait_status(run_id, "completed")

    assert run.output == "transfer approved"
    # One call asked, one call after the answer: recovery asked nothing again.
    assert Ledger.count(fi.ledger, :llm_request) == 2
    assert answers(run_id, "ask_1") == 1
    assert count_events(run_id, "run_completed") == 1

    report("parked-question-core-restart",
      recovery_ms: recovery_ms,
      answerable_after_ms: ready_ms
    )
  end

  test "a wait keeps its deadline across a core restart", fi do
    Script.push(fi.script, [
      Script.tool_calls([{"wait_1", "wait", %{"seconds" => 3, "reason" => "cool down"}}]),
      Script.text("woke")
    ])

    start_worker(fi)

    # A resumed wait computes what is left in whole seconds, so where in a
    # second it paused matters (P3.3). Here it pauses early in a second
    # and resumes 1.2s later, inside the next one: the case that holds.
    sleep_to_ms_of_second(50)
    run_id = send_message(fi, "wait a bit", "c-wait")
    wait_until(fn -> "waiting_for_timer" in event_types(run_id) end)
    paused = first_event(run_id, "waiting_for_timer").inserted_at

    assert rem(paused.microsecond |> elem(0), 1_000_000) < 600_000,
           "setup: paused at #{paused}, not early in a second"

    sleep_until(DateTime.add(paused, 1_200, :millisecond))
    restart_core(fi)
    start_worker(fi)
    recovery_ms = resume(fi)

    wait_status(run_id, "completed", 6_000)
    woke = first_event(run_id, "tool_result").inserted_at
    elapsed = DateTime.diff(woke, paused, :millisecond)

    # Measured between the run's own events. Remaining time is counted in
    # whole seconds, so up to a second late is by design. A restart that
    # starts the whole wait again lands past 4.2s; one that wakes at once
    # on resume, at about 1.2s.
    assert elapsed >= 2_950, "wait ended #{elapsed}ms after it began: the deadline was not kept"
    assert elapsed < 4_100, "wait took #{elapsed}ms after a restart 1.2s in"
    assert Ledger.count(fi.ledger, :llm_request) == 2

    report("wait-deadline-core-restart",
      recovery_ms: recovery_ms,
      wait_elapsed_ms: elapsed,
      wait_seconds: 3
    )
  end

  test "a pending child keeps its identity when the parent dies and core restarts", fi do
    child = create_subagent(fi.account, %{name: "fi-child-#{System.unique_integer([:positive])}"})

    Script.push(fi.script, [
      Script.tool_calls([
        {"launch_1", "launch_agent", %{"agent_name" => child.name, "message" => "pick one"}}
      ]),
      Script.ask("child_ask", "Which one?"),
      Script.text("the second one"),
      Script.text("child chose the second one")
    ])

    start_worker(fi)
    parent_run_id = send_message(fi, "delegate", "c-parent")

    child_run = wait_until(fn -> Enum.find(child_runs(child), &(&1.status == "waiting")) end)

    restart_core(fi)
    start_worker(fi)
    recovery_ms = resume(fi)

    wait_until(fn ->
      Norns.Subagents.Registry.alive?(fi.account.id, child.id, child_conversation_key(child_run))
    end)

    wait_until(fn -> reply(fi, child_run.id, "the second one") |> elem(0) == 202 end)

    parent = wait_status(parent_run_id, "completed", 5_000)
    assert parent.output == "child chose the second one"

    # The same child, adopted rather than relaunched.
    assert Enum.map(child_runs(child), & &1.id) == [child_run.id]

    assert [launch] =
             Enum.filter(
               events(parent_run_id),
               &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == "launch_1")
             )

    assert launch.payload["data"]["run_id"] == child_run.id
    assert Ledger.count(fi.ledger, :llm_request) == 4

    report("pending-child-core-restart", recovery_ms: recovery_ms)
  end

  defp child_runs(child) do
    Repo.all(from(r in Norns.Runs.Run, where: r.subagent_id == ^child.id, order_by: r.id))
  end

  defp child_conversation_key(run) do
    Norns.Conversations.get_conversation!(run.conversation_id).key
  end

  defp reply_ready?(fi, key) do
    case subagent_pid(fi, key) do
      nil -> false
      pid -> Norns.Subagents.Process.get_state(pid).status == :waiting
    end
  end

  defp answers(run_id, tool_call_id) do
    run_id
    |> events()
    |> Enum.count(
      &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == tool_call_id)
    )
  end

  defp measure(fun) do
    started = System.monotonic_time(:millisecond)
    fun.()
    System.monotonic_time(:millisecond) - started
  end

  defp report(scenario, values) do
    fields = Enum.map_join(values, " ", fn {k, v} -> "#{k}=#{v}" end)
    IO.puts("[fault-injection] scenario=#{scenario} #{fields}")
  end
end
