defmodule Norns.Triggers.Zones do
  @moduledoc """
  Wall-clock time in IANA zones, from Postgres.

  Elixir ships with UTC only, and a time zone database dependency would be a
  second copy of the one Postgres already keeps up to date. The scheduler
  asks Postgres once a minute for the local time in each zone a trigger uses.
  """

  alias Norns.Repo

  @doc "Whether Postgres knows `tz` as a time zone name."
  def known?(tz) when is_binary(tz) and tz != "" do
    %{rows: [[known]]} =
      Ecto.Adapters.SQL.query!(Repo, "SELECT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = $1)", [tz])

    known
  end

  def known?(_), do: false

  @doc """
  The wall-clock time at the UTC instant `utc` in each of `zones`, as a map
  of zone name to a `DateTime` whose fields are local (its zone is labelled
  UTC, which only the cron matcher reads, and it reads fields).
  """
  def local_times([], _utc), do: %{}

  def local_times(zones, %DateTime{} = utc) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT tz, timezone(tz, $1::timestamptz) FROM unnest($2::text[]) AS tz",
        [utc, Enum.uniq(zones)]
      )

    Map.new(rows, fn [tz, %NaiveDateTime{} = local] -> {tz, DateTime.from_naive!(local, "Etc/UTC")} end)
  end

  @doc """
  The UTC instant of the wall-clock time `local` (a `NaiveDateTime`) in
  `tz`. A local time a clock change skips or repeats resolves as Postgres
  resolves it.
  """
  def to_utc(%NaiveDateTime{} = local, tz) do
    %{rows: [[%DateTime{} = utc]]} =
      Ecto.Adapters.SQL.query!(Repo, "SELECT timezone($2, $1::timestamp)", [local, tz])

    utc
  end

  @doc "The wall-clock time in `tz` at the UTC instant `utc`, as a `NaiveDateTime`."
  def to_local(%DateTime{} = utc, tz) do
    %{^tz => local} = local_times([tz], utc)
    DateTime.to_naive(local)
  end
end
