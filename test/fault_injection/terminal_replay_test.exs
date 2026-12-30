defmodule Norns.FaultInjection.TerminalReplayTest do
  @moduledoc """
  Reliability contract § 4, terminal work stays terminal: the parts that
  hold on the baseline. A run whose row and log both say it ended is left
  alone by recovery, however many times it runs, for success, failure and
  cancellation alike.

  A terminal event with a stale active row (the crash between the two
  writes) is the failing half; see `baseline_probes_test.exs`.
  """

  use Norns.DataCase, async: false

  import Norns.FaultInjection
  import Norns.FaultInjection.Terminal
  alias Norns.FaultInjection.Ledger

  setup do
    setup_env()
  end

  for kind <- [:completed, :failed, :cancelled] do
    test "a #{kind} run is not touched by two rounds of recovery", fi do
      %{run_id: run_id, status: status} = finish_run(fi, unquote(kind))
      before = snapshot(fi, run_id)

      for _round <- 1..2 do
        restart_core(fi)
        start_worker(fi)
        resume(fi)
        settle()
      end

      assert run(run_id).status == status
      assert snapshot(fi, run_id) == before
      assert subagent_pid(fi, conversation_key(unquote(kind))) == nil
    end
  end

  test "a terminal run's row, log and conversation agree", fi do
    %{run_id: run_id} = finish_run(fi, :completed)
    run = run(run_id)
    conversation = Norns.Conversations.get_conversation!(run.conversation_id)

    assert count_events(run_id, "run_completed") == 1
    assert List.last(conversation.messages)["content"] == run.output
    assert Ledger.count(fi.ledger, :llm_request) == 1
  end
end
