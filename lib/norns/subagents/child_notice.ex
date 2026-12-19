defmodule Norns.Subagents.ChildNotice do
  @moduledoc """
  Brings a finished child's result back to the conversation that launched
  it with `launch_agent` and `wait: false`.

  A lead that runs a team does not sit in one run waiting for all of its
  children: it starts them, and each one's result arrives as a message in
  the lead's conversation when that child ends. The message starts a new
  run of the lead if the lead is idle, joins the run under way if it is
  working, and waits (the job snoozes) while the lead is parked on a
  person's answer.

  One job per child run, enqueued when the run completes or fails, so a
  retried or replayed finish delivers once.
  """

  use Oban.Worker, queue: :default, max_attempts: 20, unique: [keys: [:run_id], period: :infinity]

  require Logger

  alias Norns.Runs
  alias Norns.Subagents.Registry

  @max_output 8_000
  @retry_seconds 30

  @doc "Enqueue the notice if `run` was launched with `wait: false`."
  def enqueue(%Runs.Run{origin: %{"notify" => true, "run_id" => parent_id}} = run) when not is_nil(parent_id) do
    %{run_id: run.id} |> new() |> Oban.insert()
  end

  def enqueue(_run), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id}}) do
    with %Runs.Run{} = child <- Runs.get_run(run_id),
         %Runs.Run{} = parent <- Runs.get_run(child.origin["run_id"]) do
      case Registry.deliver_notice(parent, text(child), %{"kind" => "child", "run_id" => child.id}) do
        {:ok, _run_id} -> :ok
        {:error, :busy} -> {:snooze, @retry_seconds}
        {:error, :agent_paused} -> {:snooze, 600}
        {:error, reason} -> {:error, reason}
      end
    else
      nil -> :ok
    end
  end

  @doc "The message the lead sees for a finished child."
  def text(%Runs.Run{} = child) do
    name = child_name(child)

    case child.status do
      "completed" ->
        "[#{name} finished: run #{child.id} completed]\n\n" <> cap(output(child))

      status ->
        error = get_in(child.failure_metadata || %{}, ["message"]) || get_in(child.failure_metadata || %{}, ["error"]) || "no error message"
        "[#{name} finished: run #{child.id} #{status}]\n\n" <> cap(to_string(error))
    end
  end

  defp child_name(child) do
    case Norns.Repo.get(Norns.Subagents.Subagent, child.subagent_id) do
      %{name: name} -> name
      _ -> "subagent #{child.subagent_id}"
    end
  end

  defp output(%{output: nil}), do: ""
  defp output(%{output: output}) when is_binary(output), do: output
  defp output(%{output: output}), do: Norns.Runtime.Content.to_text(output)

  defp cap(text) when byte_size(text) > @max_output, do: binary_part(text, 0, @max_output) <> "\n[cut]"
  defp cap(text), do: text
end
