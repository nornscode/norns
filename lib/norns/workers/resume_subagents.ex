defmodule Norns.Workers.ResumeSubagents do
  @moduledoc """
  Finds runs with status "running" that have no live process and resumes them.
  Called on application boot.
  """

  require Logger

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs.Run
  alias Norns.Subagents.Registry

  def resume_orphans do
    case orphaned_runs() do
      {:ok, runs} -> Enum.each(runs, &resume/1)
      {:error, reason} -> Logger.warning("Could not check for orphaned runs: #{inspect(reason)}")
    end
  end

  @doc """
  Start a process on `run` (its conversation preloaded) from its log. A run
  whose log has already ended is settled rather than run again.
  """
  def resume(run) do
    run = Repo.preload(run, :conversation)
    Logger.info("Resuming orphaned run #{run.id} for agent #{run.subagent_id}")

    case Registry.resume_subagent(run.id, run.subagent_id, run.account_id, conversation_key: conversation_key(run)) do
      {:ok, pid} ->
        Logger.info("Successfully resumed run #{run.id}")
        {:ok, pid}

      {:error, reason} ->
        Logger.error("Failed to resume run #{run.id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp conversation_key(%{conversation: %{key: key}}), do: key
  defp conversation_key(_run), do: "default"

  defp orphaned_runs do
    runs =
      Run
      |> where([r], r.status in ["running", "waiting"])
      |> preload(:conversation)
      |> Repo.all()
      |> Enum.reject(&Registry.alive?(&1.account_id, &1.subagent_id, conversation_key(&1)))

    {:ok, runs}
  rescue
    e -> {:error, Exception.message(e)}
  end
end
