defmodule Norns.FaultInjection.BaselineProbesTest do
  @moduledoc """
  Baseline probes: each asserts what `docs/reliability.md` requires. All
  failed on the baseline (`ca78c86`, and `e18bd2d`). A test that still
  fails carries its own `@tag :fault_probe`, excluded from the default
  suite, so CI stays green while the defect is open:

      mix test --only fault_probe test/fault_injection

  When a fix makes a probe pass, delete that test's `@tag :fault_probe`
  line and it runs in CI from then on (docs/fault-injection.md, "Promoting
  a fixed probe"). P4.* and P5.1 were promoted on `0aa2814`, which fixed
  them.
  """

  use Norns.DataCase, async: false

  import Norns.FaultInjection
  import Norns.FaultInjection.Terminal
  alias Norns.FaultInjection.{ChannelWorker, Ledger, Script}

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

  defp active(fi, key),
    do:
      fi
      |> runs_in_conversation(key)
      |> Enum.filter(&(&1.status in ["pending", "running", "waiting"]))

  # -- § 3: one subagent dies while the node stays up --

  describe "process death, node up (§ 3)" do
    @tag :fault_probe
    test "P3.1 a parked question stays answerable after its subagent process is killed", fi do
      run_id =
        parked(fi, "p-kill-park", [Script.ask("ask_1", "Approve?"), Script.text("approved")])

      kill_subagent(fi, "p-kill-park")

      accepted? = eventually?(fn -> reply(fi, run_id, "yes") |> elem(0) == 202 end, 3_000)

      assert accepted?,
             "reply to the parked run was refused for 3s after its process died: #{inspect(reply(fi, run_id, "yes"))}"

      assert wait_status(run_id, "completed").output == "approved"
    end

    @tag :fault_probe
    test "P3.2 a run whose subagent dies while a tool call is out still reaches a terminal status",
         fi do
      Script.push(fi.script, [
        Script.tool_calls([{"call_1", "send_email", %{"to" => "a@example.test"}}]),
        Script.text("done")
      ])

      # The worker acts and holds its answer; the subagent dies meanwhile.
      # A recovered run may send the call again under the same key: the
      # worker, which remembers its effects, answers that as a duplicate.
      worker =
        start_worker(fi, tool_plan: %{"send_email" => :effect_then_hold}, dedupe: true)

      run_id = send_message(fi, "send it", "p-kill-tools")
      assert_receive {:fi, :effect_done, ^worker, task}, 2_000

      kill_subagent(fi, "p-kill-tools")
      ChannelWorker.ack(worker, task["task_id"], "sent")

      reached? = eventually?(fn -> run(run_id).status in terminal_statuses() end, 5_000)

      assert reached?,
             "run #{run_id} is still #{run(run_id).status} 5s after its process died; log: #{inspect(event_types(run_id))}"

      assert Ledger.count(fi.ledger, :effect) == 1
    end

    @tag :fault_probe
    test "P2.1 a message into a conversation whose parked process died answers the question, not a second run",
         fi do
      run_id = parked(fi, "p-kill-second", [Script.ask("ask_1", "Which colour?"), :hold])
      kill_subagent(fi, "p-kill-second")

      {status, body} =
        api(fi, :post, "/api/v2/subagents/#{fi.subagent.id}/messages", %{
          "content" => "blue",
          "conversation_key" => "p-kill-second"
        })

      active = active(fi, "p-kill-second")

      assert length(active) <= 1,
             "#{length(active)} active runs in one conversation: #{inspect(Enum.map(active, &{&1.id, &1.status}))}"

      assert {status, body["run_id"]} == {202, run_id}
    end

    @tag :fault_probe
    test "P3.3 a wait resumed after a core restart keeps its deadline wherever in a second it paused",
         fi do
      Script.push(fi.script, [
        Script.tool_calls([{"wait_1", "wait", %{"seconds" => 3, "reason" => "cool down"}}]),
        Script.text("woke")
      ])

      start_worker(fi)

      # Paused about half-way into a second, resumed just after the second
      # after next begins: 1.4-1.5s have passed, but the two whole-second
      # timestamps are 2s apart.
      sleep_to_ms_of_second(450)
      run_id = send_message(fi, "wait a bit", "p-wait")
      wait_until(fn -> "waiting_for_timer" in event_types(run_id) end)
      paused = first_event(run_id, "waiting_for_timer").inserted_at
      frac_ms = div(elem(paused.microsecond, 0), 1_000)
      assert frac_ms in 400..900, "setup: paused #{frac_ms}ms into a second"

      sleep_until(paused |> DateTime.truncate(:second) |> DateTime.add(2_050, :millisecond))
      restart_core(fi)
      start_worker(fi)
      resume(fi)

      wait_status(run_id, "completed", 6_000)

      elapsed =
        DateTime.diff(first_event(run_id, "tool_result").inserted_at, paused, :millisecond)

      assert elapsed >= 2_950,
             "a 3s wait ended #{elapsed}ms after it began (paused #{frac_ms}ms into a second, restarted #{2_050 - frac_ms}ms later)"
    end
  end

  # -- § 4: a terminal event with a stale active row --

  describe "terminal replay (§ 4)" do
    for {kind, stale} <- [completed: "running", failed: "running", cancelled: "waiting"] do
      test "P4.#{kind} a #{kind} run whose row still says #{stale} is reconciled, not re-run, across two recoveries",
           fi do
        %{run_id: run_id, status: status} = finish_run(fi, unquote(kind))
        before = snapshot(fi, run_id)

        # The crash between appending the terminal event and updating the row.
        {:ok, _} = Norns.Runs.update_run(run(run_id), %{status: unquote(stale)})

        for _round <- 1..2 do
          restart_core(fi)
          start_worker(fi)
          resume(fi)
          settle()
        end

        after_recovery = snapshot(fi, run_id)

        assert {run(run_id).status, after_recovery.llm_requests, after_recovery.terminal_events,
                after_recovery.runs} ==
                 {status, before.llm_requests, before.terminal_events, before.runs},
               "after two recoveries: status #{run(run_id).status}, model requests #{before.llm_requests} -> #{after_recovery.llm_requests}, " <>
                 "terminal events #{before.terminal_events} -> #{after_recovery.terminal_events}; new events: " <>
                 inspect(Enum.map(after_recovery.events -- before.events, &elem(&1, 1)))

        assert after_recovery.conversation == before.conversation
      end
    end
  end

  # -- § 5: core restarts first, the worker reconnects last --

  describe "worker reconnect last (§ 5)" do
    test "P5.1 a call re-dispatched after recovery with no worker connected keeps its key, and the effect happens once",
         fi do
      Script.push(fi.script, [
        Script.tool_calls([{"call_fx", "send_email", %{"to" => "ops@example.test"}}]),
        Script.text("email sent")
      ])

      start_worker(fi, tool_plan: %{"send_email" => :effect_then_hold})
      run_id = send_message(fi, "send the email", "p-reconnect-last")
      assert_receive {:fi, :effect_done, _, _}, 2_000

      restart_core(fi)
      # Recovery runs with the catalog empty: no worker has reconnected yet.
      resume(fi)

      # The re-dispatched call must be queued, unserved, before any worker
      # joins; a sleep would not prove that ordering.
      wait_until(
        fn ->
          fi.account.id
          |> Norns.Workers.TaskQueue.peek()
          |> Enum.any?(&(&1[:tool_name] == "send_email" and &1[:run_id] == run_id))
        end,
        3_000,
        fn ->
          "the call was never queued: #{inspect(Norns.Workers.TaskQueue.peek(fi.account.id))}"
        end
      )

      start_worker(fi, dedupe: true)

      wait_status(run_id, "completed", 5_000)

      [tool_call] = Enum.filter(events(run_id), &(&1.event_type == "tool_call"))
      recorded = tool_call.payload["idempotency_key"]
      keys = fi.ledger |> Ledger.entries(:delivery) |> Enum.map(& &1.idempotency_key)

      assert {keys, Ledger.count(fi.ledger, :effect)} == {[recorded, recorded], 1},
             "recorded key #{inspect(recorded)}; deliveries carried #{inspect(keys)}; effects #{Ledger.count(fi.ledger, :effect)}"
    end
  end

  # -- § 1: an answer resolves only its intended question --

  describe "duplicate and misdirected replies (§ 1)" do
    @tag :fault_probe
    test "P1.1 a reply addressed to an earlier run must not answer the next run's question", fi do
      first =
        parked(fi, "p-two-runs", [
          Script.ask("ask_a", "First?"),
          Script.text("first done"),
          Script.ask("ask_b", "Second?")
        ])

      assert {202, _} = reply(fi, first, "yes")
      wait_status(first, "completed")

      second = send_message(fi, "again", "p-two-runs")
      wait_status(second, "waiting")
      before = event_types(second)

      {status, _} = reply(fi, first, "yes to the first")
      Process.sleep(100)

      assert {status, run(second).status, event_types(second), answers(second, "ask_b")} ==
               {409, "waiting", before, 0},
             "reply to run #{first} returned #{status} and run #{second} is #{run(second).status} with #{answers(second, "ask_b")} answer(s) to ask_b"
    end

    @tag :fault_probe
    test "P1.2 the same after a core restart between the second question and the stale reply",
         fi do
      first =
        parked(fi, "p-two-runs-restart", [
          Script.ask("ask_a", "First?"),
          Script.text("first done"),
          Script.ask("ask_b", "Second?")
        ])

      assert {202, _} = reply(fi, first, "yes")
      wait_status(first, "completed")
      second = send_message(fi, "again", "p-two-runs-restart")
      wait_status(second, "waiting")

      restart_core(fi)
      start_worker(fi)
      resume(fi)
      wait_until(fn -> subagent_pid(fi, "p-two-runs-restart") end)
      settle()

      {status, _} = reply(fi, first, "yes to the first")
      Process.sleep(100)

      assert {status, answers(second, "ask_b")} == {409, 0},
             "after restart, reply to run #{first} returned #{status}; ask_b answered #{answers(second, "ask_b")} time(s)"
    end

    @tag :fault_probe
    test "P1.3 a retried reply naming the first question must not answer the second question of the same run",
         fi do
      run_id =
        parked(fi, "p-two-questions", [
          Script.ask("ask_1", "First?"),
          Script.ask("ask_2", "Second?"),
          Script.text("both answered")
        ])

      assert {202, _} = reply(fi, run_id, "yes", %{"tool_call_id" => "ask_1"})

      wait_until(fn ->
        "waiting_for_user" in (event_types(run_id) |> Enum.drop_while(&(&1 != "tool_result")))
      end)

      wait_status(run_id, "waiting")

      # A client that timed out on its first reply sends it again.
      {status, _} = reply(fi, run_id, "yes", %{"tool_call_id" => "ask_1"})
      Process.sleep(100)

      assert {status, answers(run_id, "ask_2")} == {409, 0},
             "a repeat of the ask_1 reply returned #{status} and answered ask_2 #{answers(run_id, "ask_2")} time(s)"
    end

    # The ambiguous case. A client sends the same body twice, with no
    # question named, because the first response was lost. By the time the
    # retry lands the run has asked its next question. The server cannot
    # tell this retry from an answer to the second question, so § 1 can
    # only hold if an explicit reply has to say what it answers. This probe
    # asserts the strict reading: an explicit reply that names no question
    # is not applied to a question other than the one open when it was
    # sent. The fix may instead require a question id (422 without one) or
    # honour a client idempotency key; either way, change this test as a
    # recorded decision, not to make it pass.
    @tag :fault_probe
    test "P1.4 an identical no-ID retry of an accepted reply is not applied to the next question",
         fi do
      run_id =
        parked(fi, "p-no-id-retry", [
          Script.ask("ask_1", "Deploy to staging?"),
          Script.ask("ask_2", "Deploy to production?"),
          Script.text("deployed")
        ])

      assert {202, _} = reply(fi, run_id, "yes")
      wait_until(fn -> answers(run_id, "ask_1") == 1 and run(run_id).status == "waiting" end)

      {status, _} = reply(fi, run_id, "yes")
      Process.sleep(100)

      assert {status in 400..499, answers(run_id, "ask_2")} == {true, 0},
             "a no-ID retry returned #{status} and answered ask_2 #{answers(run_id, "ask_2")} time(s)"
    end
  end
end
