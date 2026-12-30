defmodule Norns.FaultInjection.Terminal do
  @moduledoc "Runs that ended one of three ways, and what to compare after recovery."

  import ExUnit.Assertions
  import Norns.FaultInjection

  alias Norns.FaultInjection.{Ledger, Script}

  def conversation_key(kind), do: "c-terminal-#{kind}"

  @doc "Drive a run to `:completed`, `:failed` (the model call fails) or `:cancelled` (cancelled while parked)."
  def finish_run(fi, kind) do
    worker = start_worker(fi)
    key = conversation_key(kind)

    run_id =
      case kind do
        :completed ->
          Script.push(fi.script, Script.text("done"))
          run_id = send_message(fi, "finish", key)
          wait_status(run_id, "completed")
          run_id

        :failed ->
          Script.push(fi.script, %{"status" => "error", "error" => "provider exploded"})
          run_id = send_message(fi, "fail", key)
          wait_status(run_id, "failed")
          run_id

        :cancelled ->
          Script.push(fi.script, Script.ask("ask_c", "Proceed?"))
          run_id = send_message(fi, "park", key)
          wait_status(run_id, "waiting")
          assert {200, _} = api(fi, :post, "/api/v2/runs/#{run_id}/cancel")
          run = wait_status(run_id, "failed")
          assert run.failure_metadata["error_code"] == "cancelled"
          run_id
      end

    kill_worker(fi, worker)
    %{run_id: run_id, status: run(run_id).status}
  end

  @doc "Everything recovery must not change: event log, model calls, child runs, conversation."
  def snapshot(fi, run_id) do
    run = run(run_id)

    %{
      events: Enum.map(events(run_id), &{&1.sequence, &1.event_type}),
      terminal_events:
        Enum.count(events(run_id), &(&1.event_type in ["run_completed", "run_failed"])),
      llm_requests: Ledger.count(fi.ledger, :llm_request),
      runs: length(runs_in_conversation(fi, conversation_key_of(run))),
      conversation:
        run.conversation_id && Norns.Conversations.get_conversation!(run.conversation_id).messages
    }
  end

  defp conversation_key_of(%{conversation_id: id}),
    do: Norns.Conversations.get_conversation!(id).key

  @doc "Give a resumed process time to do whatever it was going to do."
  def settle(ms \\ 400) do
    Process.sleep(ms)
    sync_registry()
  end
end
