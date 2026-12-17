defmodule Norns.Retention do
  @moduledoc """
  How long finished runs are kept.

  Norns keeps every run and its event log forever unless told otherwise.
  An operator can set a number of days, for every account in config or per
  account through `Norns.Limits.retention_days/1`:

      config :norns, Norns.Retention, days: 90

  Then `prune/1` (hourly, `Norns.Workers.RetentionJob`) deletes runs that
  finished (completed, failed or superseded) longer ago than that, with
  their events. Runs still under way or waiting are never pruned, however
  old. What points at a pruned run (a child run's parent, a goal entry, a
  connection message) keeps its own row and loses the link.

  Conversations are not runs: their history is what an agent remembers,
  and it stays.
  """

  import Ecto.Query
  require Logger

  alias Norns.Repo
  alias Norns.Runs.Run

  @finished ["completed", "failed", "superseded"]
  @batch 500

  @doc """
  Prune every account that has a retention period. Returns
  `%{account_id => runs_deleted}` for the accounts that lost any.
  """
  def prune(now \\ DateTime.utc_now()) do
    Repo.all(from a in Norns.Accounts.Account, select: a.id)
    |> Enum.reduce(%{}, fn account_id, acc ->
      case prune_account(account_id, now) do
        0 -> acc
        n -> Map.put(acc, account_id, n)
      end
    end)
  end

  @doc "Prune one account's finished runs older than its retention period."
  def prune_account(account_id, now \\ DateTime.utc_now()) do
    case Norns.Limits.retention_days(account_id) do
      days when is_integer(days) and days > 0 ->
        cutoff = DateTime.add(now, -days * 86_400, :second)
        deleted = delete_batches(account_id, cutoff, 0)
        if deleted > 0, do: Logger.info("Retention: pruned #{deleted} runs of account #{account_id} older than #{days} days")
        deleted

      _ ->
        0
    end
  end

  @doc "The oldest moment a run of the account is kept from, or nil when all are kept."
  def cutoff(account_id, now \\ DateTime.utc_now()) do
    case Norns.Limits.retention_days(account_id) do
      days when is_integer(days) and days > 0 -> DateTime.add(now, -days * 86_400, :second)
      _ -> nil
    end
  end

  # Batches keep each delete (and its cascade to run_events) short.
  defp delete_batches(account_id, cutoff, total) do
    ids =
      Repo.all(
        from r in Run,
          where: r.account_id == ^account_id and r.status in @finished and r.updated_at < ^cutoff,
          order_by: [asc: r.id],
          limit: @batch,
          select: r.id
      )

    case ids do
      [] ->
        total

      ids ->
        {n, _} = Repo.delete_all(from r in Run, where: r.id in ^ids)
        if length(ids) < @batch, do: total + n, else: delete_batches(account_id, cutoff, total + n)
    end
  end
end
