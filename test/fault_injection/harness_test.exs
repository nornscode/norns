defmodule Norns.FaultInjection.HarnessTest do
  # The harness itself: a disposable channel worker serves a run end to end
  # over the public protocol, and the ledger sees what it did.
  use Norns.DataCase, async: false

  import Norns.FaultInjection
  alias Norns.FaultInjection.{Ledger, Script}

  setup do
    setup_env()
  end

  test "a channel worker serves an llm step and a tool call through the REST API", fi do
    Script.push(fi.script, [
      Script.tool_calls([{"call_1", "send_email", %{"to" => "a@example.test"}}]),
      Script.text("sent")
    ])

    start_worker(fi)
    run_id = send_message(fi, "email a", "smoke")

    run = wait_status(run_id, "completed")
    assert run.output == "sent"
    assert Ledger.count(fi.ledger, :llm_request) == 2
    assert [%{idempotency_key: "run:" <> _, run_id: ^run_id}] = Ledger.entries(fi.ledger, :effect)
  end
end
