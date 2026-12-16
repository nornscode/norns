defmodule Norns.Workers.TriggerScheduler do
  @moduledoc """
  Minutely Oban job that fires due cron triggers, and resumes Agents whose
  spend-cap pause has run out (`Norns.Agents.Control.resume_expired/0`), and
  marks goals past their deadline missed (`Norns.Goals.expire_due/1`).

  The Cron plugin enqueues this every minute (`config.exs`); the actual
  per-trigger dedupe lives in `Norns.Triggers.fire_due/1`, so an overlapping
  or retried job cannot double-fire. `max_attempts: 1` — a missed minute is
  a missed firing, not something to replay late against a fresh minute.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias Norns.Triggers

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    minute = %{DateTime.utc_now() | second: 0, microsecond: {0, 6}}
    # First, so an Agent whose spend-cap pause ends this minute fires too.
    Norns.Agents.Control.resume_expired()
    # Goals past their deadline are missed before their triggers fire.
    Norns.Goals.expire_due()
    {_fired, _skipped} = Triggers.fire_due(minute)
    :ok
  end
end
