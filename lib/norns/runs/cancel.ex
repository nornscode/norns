defmodule Norns.Runs.Cancel do
  @moduledoc """
  Stop a run that is under way.

  The process that owns the run does the work (`Norns.Subagents.Process.cancel/2`):
  it fails the run with the policy code `cancelled`, sends the same broadcast
  as any other failure, so the dashboard, the subagent channel and run webhooks
  all hear `run.failed`, and goes idle for the conversation's next message.
  A task already dispatched to a worker finishes there; its result comes back
  as a stale `task_result` and is dropped.

  A run with no live process (orphaned by a crash, before recovery has
  picked it up) is failed here directly, with the same event, metadata and
  notifications, so a caller cannot tell the two apart. If a process takes
  the run up meanwhile, the orphan end is refused and the cancel goes to it.
  """

  alias Norns.Runs
  alias Norns.Runs.RunWebhooks
  alias Norns.Runtime.{Errors, Events, EventValidator}

  @message "Cancelled by user"

  @doc "The error a cancelled run fails with."
  def error, do: Errors.classify({:policy, :cancelled, @message})

  @doc """
  Cancel `run`. `{:ok, run}` with the run as it now stands; `{:error, :finished}`
  if it had already completed or failed, by its row or by its log.
  """
  def cancel(%Runs.Run{status: status}) when status in ["completed", "failed", "superseded"], do: {:error, :finished}

  def cancel(%Runs.Run{} = run) do
    case Norns.Subagents.Registry.cancel_run(run.account_id, run) do
      :ok -> {:ok, Runs.get_run!(run.id)}
      {:error, :not_running} -> cancel_unheld(run)
      {:error, reason} -> {:error, reason}
    end
  end

  # No process answered for the run. One may have taken it up since: then
  # the orphan end is refused, and the cancel goes to that process.
  defp cancel_unheld(run) do
    case fail_orphan(run, error()) do
      {:error, :held} ->
        case Norns.Subagents.Registry.cancel_run(run.account_id, run) do
          :ok -> {:ok, Runs.get_run!(run.id)}
          {:error, reason} -> {:error, reason}
        end

      other ->
        other
    end
  end

  # No process holds the run. Do what the process would have done, minus the
  # conversation bookkeeping it alone owns: the event and the row in one
  # write. A log that already has an end keeps it (`{:error, :finished}`),
  # and the run is resumed now, which brings its row and conversation in
  # line with that end rather than waiting for the next boot to.
  #
  # Also how recovery fails a run it gave up on (`Norns.Subagents.Recovery`),
  # with its own error.
  @doc false
  def fail_orphan(run, error) do
    payload =
      error
      |> Errors.to_metadata()
      |> Map.put("retry_decision", "terminal")

    {:ok, event} = Events.run_failed(payload)

    case end_orphan(run, event, %{
           status: "failed",
           failure_metadata: Map.put(payload, "schema_version", EventValidator.schema_version())
         }) do
      {:ok, run} ->
        notification = %{error: error.message, subagent_id: run.subagent_id, run_id: run.id}
        Phoenix.PubSub.broadcast(Norns.PubSub, "agent:#{run.subagent_id}", {:error, notification})
        Norns.Runs.broadcast_activity(run, :error)
        RunWebhooks.notify(run.account_id, run, :error, notification)
        Norns.Connections.Outbound.notify(run.account_id, run, :error, notification)
        {:ok, run}

      # Only a row still active under an ended log needs a resume to bring it
      # in line; a run that finished on its own is left alone.
      {:error, :ended} ->
        if Runs.get_run!(run.id).status in ["pending", "running", "waiting"],
          do: Norns.Workers.ResumeSubagents.resume(run)

        {:error, :finished}

      {:error, :held} ->
        {:error, :held}
    end
  end

  @doc """
  `Runs.end_run/4` for a run no process holds. Under the run's lock it
  checks the log has no end yet (`{:error, :ended}`), then that no live
  process has claimed the run
  (`Norns.Subagents.Registry.claim_run/1`); if one has, nothing is written
  and the answer is `{:error, :held}`. A process claims a run before it
  reads the run's log under the same lock, so either this end commits
  first and the process settles on it, or the process holds the run and
  this end is refused: never an ended row that a process then resumes.
  """
  def end_orphan(run, event, attrs) do
    Norns.Repo.transaction(fn ->
      Runs.lock_run!(run.id)

      # An ended log first: a process may still hold the claim on a run it
      # has finished, and that run is finished, not held.
      if Runs.terminal_event(run.id), do: Norns.Repo.rollback(:ended)

      with :error <- Norns.Subagents.Registry.run_holder(run.id),
           {:ok, ended} <- Runs.end_run(run, event, attrs) do
        ended
      else
        {:ok, _pid} -> Norns.Repo.rollback(:held)
        {:error, reason} -> Norns.Repo.rollback(reason)
      end
    end)
  end
end
