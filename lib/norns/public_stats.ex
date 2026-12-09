defmodule Norns.PublicStats do
  @moduledoc """
  Instance-wide counts that are safe to show to anyone: how many agents
  exist and how many runs they have made. Aggregates only, no names, ids or
  content, and across all tenants so no single tenant is singled out.

  Off unless the operator turns it on (`NORNS_PUBLIC_STATS=true`). Results
  are cached for a minute so a public page can't turn into a query load.
  """

  import Ecto.Query

  alias Norns.Agents.Agent
  alias Norns.Repo
  alias Norns.Runs.Run

  @ttl_ms 60_000
  @key {__MODULE__, :cache}

  def enabled?, do: Keyword.get(config(), :enabled, false)

  @doc "Origins allowed to read the stats from a browser; `[\"*\"]` means any."
  def allowed_origins, do: Keyword.get(config(), :origins, ["*"])

  def get do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@key, nil) do
      {at, stats} when now - at < @ttl_ms ->
        stats

      _ ->
        stats = compute()
        :persistent_term.put(@key, {now, stats})
        stats
    end
  end

  @doc false
  def reset_cache, do: :persistent_term.erase(@key)

  defp compute do
    day_ago = DateTime.add(DateTime.utc_now(), -86_400, :second)

    %{
      agents: Repo.aggregate(from(a in Agent, where: is_nil(a.archived_at)), :count),
      runs: Repo.aggregate(Run, :count),
      runs_24h: Repo.aggregate(from(r in Run, where: r.inserted_at >= ^day_ago), :count)
    }
  end

  defp config, do: Application.get_env(:norns, :public_stats, [])
end
