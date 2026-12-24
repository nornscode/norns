defmodule Norns.Workers.ResumeSubagents do
  @moduledoc """
  Finds active runs (pending, running or waiting) that no live process holds
  and resumes them. Called on application boot, and on an interval by
  `Norns.Subagents.Recovery`.

  It works run by run, not conversation by conversation: a process alive on
  a run's conversation counts only if it holds that run. When the process
  there is idle, it is told to take the run up (`{:adopt, run_id}`); when
  it holds another run, the conversation has two active runs and nothing
  here chooses between them. A conversation with more than one active run
  is logged and left for `Norns.Release.audit_active_runs/0`. A run whose
  subagent is archived or whose Agent is paused is left alone.
  """

  require Logger

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs.Run
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.Registry

  @active ["pending", "running", "waiting"]

  def resume_orphans do
    case orphaned_runs() do
      {:ok, runs} -> Enum.each(runs, &recover/1)
      {:error, reason} -> Logger.warning("Could not check for orphaned runs: #{inspect(reason)}")
    end
  end

  @doc """
  Start a process on `run` (its conversation preloaded) from its log. A run
  whose log has already ended is settled rather than run again. A process
  already on the conversation is told to take the run up when idle.
  """
  def resume(run) do
    run = Repo.preload(run, :conversation)
    Logger.info("Resuming orphaned run #{run.id} for agent #{run.subagent_id}")

    case Registry.resume_subagent(run.id, run.subagent_id, run.account_id, conversation_key: conversation_key(run)) do
      {:ok, pid} ->
        Logger.info("Successfully resumed run #{run.id}")
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        send(pid, {:adopt, run.id})
        {:ok, pid}

      {:error, reason} ->
        Logger.error("Failed to resume run #{run.id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp recover(run) do
    case Norns.Subagents.Recovery.allowed(run) do
      :ok -> resume(run)
      reason -> Logger.info("Not resuming run #{run.id}: #{reason}")
    end
  end

  defp conversation_key(%{conversation: %{key: key}}), do: key
  defp conversation_key(_run), do: "default"

  defp orphaned_runs do
    runs =
      Run
      |> where([r], r.status in @active)
      |> order_by([r], asc: r.id)
      |> preload(:conversation)
      |> Repo.all()

    {duplicated, single} =
      runs
      |> Enum.group_by(& &1.conversation_id)
      |> Enum.split_with(fn {conversation_id, group} -> conversation_id && length(group) > 1 end)

    for {conversation_id, group} <- duplicated do
      Logger.error(
        "Conversation #{conversation_id} has #{length(group)} active runs (#{Enum.map_join(group, ", ", & &1.id)}); " <>
          "not resuming any; see Norns.Release.audit_active_runs/0"
      )
    end

    {:ok, single |> Enum.flat_map(&elem(&1, 1)) |> Enum.reject(&held?/1) |> Enum.sort_by(& &1.id)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp held?(run) do
    case Registry.lookup(run.account_id, run.subagent_id, conversation_key(run)) do
      :error ->
        false

      {:ok, pid} ->
        try do
          SubagentProcess.get_state(pid).run_id == run.id
        catch
          # Busy in a long callback: it is alive and may well hold the run.
          :exit, _ -> true
        end
    end
  end
end
