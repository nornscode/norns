defmodule Norns.Runs.Introspection do
  @moduledoc """
  What a subagent sees of one of the account's runs: the `inspect_run`
  built-in. Listing runs is `history_query` (`Norns.History.Query`).

  It is a read over the event log, scoped to the caller's account and
  agent scope (`Norns.Agents`; a subagent sees its own agent), and
  returns a small, fixed-shape map. A run's raw log is too large for a model's
  context, so `inspect_run` hands back `Norns.Runs.TraceSummary` plus the
  run's task and outcome, each truncated. The summary's sequence ranges stay
  in the output so a human (or a future tool) can drill into the full log.
  """

  alias Norns.Runs
  alias Norns.Runs.Run

  @inspect_excerpt 1000

  @doc """
  One run in detail: the trace summary, the task it was given, its output or
  error, and the question it is parked on, if any.

  Returns `{:ok, map}` or `{:error, "run_not_found"}`. A run in another
  account is reported as not found.
  """
  def inspect_run(account_id, run_id, agents \\ :all) do
    with {:ok, id} <- parse_id(run_id),
         {:ok, %Run{} = run} <- Runs.fetch_run(account_id, id, agents),
         {:ok, summary} <- Runs.trace_summary(id) do
      {:ok,
       summary
       |> Map.put(:task, run |> task() |> truncate(@inspect_excerpt))
       |> Map.put(:output, outcome(run, @inspect_excerpt))
       |> Map.put(:pending_question, pending_question(run))}
    else
      _ -> {:error, "run_not_found"}
    end
  end

  defp parse_id(id) when is_integer(id), do: {:ok, id}

  defp parse_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_id(_), do: :error

  defp task(%Run{input: %{"user_message" => msg}}) when is_binary(msg), do: msg
  defp task(_), do: nil

  defp outcome(%Run{status: "completed", output: output}, max), do: truncate(output, max)

  defp outcome(%Run{status: "failed", failure_metadata: meta}, max) do
    case meta do
      %{"error" => error} when is_binary(error) -> truncate("error: " <> error, max)
      _ -> "error"
    end
  end

  defp outcome(_run, _max), do: nil

  defp pending_question(%Run{status: "waiting"} = run) do
    case Runs.pending_question(run) do
      %{"question" => q} when is_binary(q) -> q
      _ -> nil
    end
  end

  defp pending_question(_run), do: nil

  defp truncate(nil, _max), do: nil

  defp truncate(str, max) when is_binary(str) do
    if String.length(str) > max, do: String.slice(str, 0, max) <> "… (truncated)", else: str
  end

  defp truncate(_other, _max), do: nil
end
