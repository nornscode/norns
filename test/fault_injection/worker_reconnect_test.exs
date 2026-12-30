defmodule Norns.FaultInjection.WorkerReconnectTest do
  @moduledoc """
  Reliability contract § 5, retries preserve side-effect identity: the parts
  that hold on the baseline. A worker does a harmless effect and dies before
  acknowledging it; the effect is counted in the external ledger, not in the
  runtime's log.

  The case the contract singles out (core restarts first and the worker
  reconnects last, so recovery runs with an empty catalog) fails on the
  baseline; see `baseline_probes_test.exs`.
  """

  use Norns.DataCase, async: false

  import Norns.FaultInjection
  alias Norns.FaultInjection.{Ledger, Script}

  setup do
    setup_env()
  end

  defp effect_then_die(fi, conversation_key) do
    Script.push(fi.script, [
      Script.tool_calls([{"call_fx", "send_email", %{"to" => "ops@example.test"}}]),
      Script.text("email sent")
    ])

    worker = start_worker(fi, tool_plan: %{"send_email" => :effect_then_hold})
    run_id = send_message(fi, "send the email", conversation_key)
    assert_receive {:fi, :effect_done, ^worker, _task}, 2_000
    {worker, run_id}
  end

  test "core stays up: the call is re-dispatched with its key, and a deduplicating worker acts once",
       fi do
    {worker, run_id} = effect_then_die(fi, "c-redispatch")
    kill_worker(fi, worker)
    start_worker(fi, dedupe: true)

    assert wait_status(run_id, "completed").output == "email sent"
    assert Ledger.count(fi.ledger, :effect) == 1
    assert Ledger.count(fi.ledger, :duplicate) == 1
    assert_same_identity(fi, run_id)
    assert count_events(run_id, "tool_duplicate") == 1
  end

  test "core restarts first and the worker is back before recovery: same key, one effect", fi do
    {_worker, run_id} = effect_then_die(fi, "c-restart-worker-first")

    restart_core(fi)
    start_worker(fi, dedupe: true)
    resume(fi)

    assert wait_status(run_id, "completed").output == "email sent"
    assert Ledger.count(fi.ledger, :effect) == 1
    assert_same_identity(fi, run_id)
  end

  # The contract's own caveat: a stable key alone cannot make an arbitrary
  # worker exactly-once. A worker that ignores the key acts twice, and the
  # second delivery carries the same key it ignored.
  test "a worker that ignores the key acts twice under the same key", fi do
    {worker, run_id} = effect_then_die(fi, "c-naive")
    kill_worker(fi, worker)
    start_worker(fi, dedupe: false)

    wait_status(run_id, "completed")
    assert Ledger.count(fi.ledger, :effect) == 2
    assert_same_identity(fi, run_id)
  end

  test "an llm worker that dies mid-call under retry_last_step: the step is retried when a worker returns",
       fi do
    {:ok, _} =
      Norns.Subagents.update_subagent(fi.subagent, %{
        model_config: %{"on_failure" => "retry_last_step"}
      })

    Script.push(fi.script, [:hold, Script.text("answered on retry")])
    worker = start_worker(fi)

    run_id = send_message(fi, "think", "c-llm-retry")
    assert_receive {:fi, :llm_held, ^worker, _}, 2_000
    kill_worker(fi, worker)

    wait_until(fn -> "retry" in event_types(run_id) end)
    start_worker(fi)

    assert wait_status(run_id, "completed", 5_000).output == "answered on retry"
    assert Ledger.count(fi.ledger, :llm_request) == 2
  end

  test "an llm worker that dies mid-call under the default policy fails the run, and row and log agree",
       fi do
    Script.push(fi.script, [:hold])
    worker = start_worker(fi)

    run_id = send_message(fi, "think", "c-llm-stop")
    assert_receive {:fi, :llm_held, ^worker, _}, 2_000
    kill_worker(fi, worker)

    run = wait_status(run_id, "failed")
    assert run.failure_metadata["error_code"] == "worker_disconnected"
    assert count_events(run_id, "run_failed") == 1
  end

  defp assert_same_identity(fi, run_id) do
    deliveries = Ledger.entries(fi.ledger, :delivery)
    assert length(deliveries) == 2
    [first, second] = deliveries

    [tool_call] = Enum.filter(events(run_id), &(&1.event_type == "tool_call"))
    recorded = tool_call.payload["idempotency_key"]

    assert is_binary(recorded)
    assert first.idempotency_key == recorded
    assert second.idempotency_key == recorded
    assert second.run_id == run_id
    assert second.subagent_id == fi.subagent.id
  end
end
