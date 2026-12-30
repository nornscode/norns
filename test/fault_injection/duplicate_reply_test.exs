defmodule Norns.FaultInjection.DuplicateReplyTest do
  @moduledoc """
  Reliability contract § 1, an answer resolves only its intended question:
  the parts that hold on the baseline. Replies go through
  `POST /api/v2/runs/:id/reply`, the way a client would send them.

  Replies addressed to the wrong run or the wrong question are the failing
  half; see `baseline_probes_test.exs`.
  """

  use Norns.DataCase, async: false

  import Norns.FaultInjection
  alias Norns.FaultInjection.{Ledger, Script}

  setup do
    setup_env()
  end

  defp parked(fi, key, steps) do
    Script.push(fi.script, steps)
    start_worker(fi)
    run_id = send_message(fi, "ask me", key)
    wait_status(run_id, "waiting")
    run_id
  end

  defp answers(run_id, id),
    do:
      run_id
      |> events()
      |> Enum.count(&(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == id))

  test "two concurrent replies to one question: one is accepted, one tool result is logged", fi do
    run_id = parked(fi, "c-race", [Script.ask("ask_1", "Ship it?"), Script.text("shipped")])

    statuses =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> reply(fi, run_id, "yes") |> elem(0) end) end)
      |> Enum.map(&Task.await/1)
      |> Enum.sort()

    assert statuses == [202, 409]
    wait_status(run_id, "completed")
    assert answers(run_id, "ask_1") == 1
    assert Ledger.count(fi.ledger, :llm_request) == 2
  end

  test "a repeated reply after the run finished is rejected and changes nothing", fi do
    run_id = parked(fi, "c-repeat", [Script.ask("ask_1", "Ship it?"), Script.text("shipped")])
    assert {202, _} = reply(fi, run_id, "yes")
    wait_status(run_id, "completed")
    before = event_types(run_id)

    assert {409, _} = reply(fi, run_id, "yes")
    Process.sleep(100)
    assert event_types(run_id) == before
    assert Ledger.count(fi.ledger, :llm_request) == 2
  end

  test "a reply is answerable again after a core restart, and only once", fi do
    run_id =
      parked(fi, "c-restart-reply", [Script.ask("ask_1", "Ship it?"), Script.text("shipped")])

    restart_core(fi)
    start_worker(fi)
    resume(fi)

    wait_until(fn -> reply(fi, run_id, "yes") |> elem(0) == 202 end)
    wait_status(run_id, "completed")
    assert {409, _} = reply(fi, run_id, "yes")
    assert answers(run_id, "ask_1") == 1
  end

  # The unambiguous half of a no-ID retry: it lands while the run is working
  # on the answer and no question is open, so there is nothing for it to
  # answer. The ambiguous half (the next question is already open) is
  # probe P1.4.
  test "an identical no-ID retry that lands before the next question opens is refused", fi do
    run_id =
      parked(fi, "c-no-id-early", [
        Script.ask("ask_1", "Deploy to staging?"),
        :hold
      ])

    assert {202, _} = reply(fi, run_id, "yes")
    assert_receive {:fi, :llm_held, _, _}, 2_000

    assert {409, _} = reply(fi, run_id, "yes")
    assert answers(run_id, "ask_1") == 1
    assert run(run_id).status == "running"
  end

  test "a scheduled message and a child notice cannot answer a parked question", fi do
    run_id = parked(fi, "c-not-human", [Script.ask("ask_1", "Approve?")])

    for trigger_type <- ["schedule", "event", "child"] do
      assert {:error, :busy} =
               Norns.Subagents.Registry.send_message(fi.account.id, fi.subagent.id, "yes",
                 conversation_key: "c-not-human",
                 trigger_type: trigger_type
               )
    end

    assert run(run_id).status == "waiting"
    assert answers(run_id, "ask_1") == 0
  end

  # The documented input policy: a person's message while parked is the answer.
  test "an ordinary message into a parked conversation is taken as the answer", fi do
    run_id =
      parked(fi, "c-chat", [Script.ask("ask_1", "Which colour?"), Script.text("blue it is")])

    {202, %{"run_id" => answered}} =
      api(fi, :post, "/api/v2/subagents/#{fi.subagent.id}/messages", %{
        "content" => "blue",
        "conversation_key" => "c-chat"
      })

    assert answered == run_id
    assert wait_status(run_id, "completed").output == "blue it is"
    assert answers(run_id, "ask_1") == 1
  end
end
