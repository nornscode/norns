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
end
