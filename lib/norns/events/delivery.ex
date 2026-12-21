defmodule Norns.Events.Delivery do
  @moduledoc """
  An event on its way to one event trigger. `status`: `pending` (waiting for
  a busy or paused subscriber), `delivered` (a run started: `run_id`),
  `failed` (it could not start, `last_error` says why) or `dropped` (still
  pending a day later, or its trigger went away).
  """

  use Ecto.Schema

  schema "event_deliveries" do
    field :status, :string, default: "pending"
    field :attempts, :integer, default: 0
    field :last_error, :string
    field :delivered_at, :utc_datetime_usec

    belongs_to :event, Norns.Events.Event
    belongs_to :trigger, Norns.Triggers.Trigger
    belongs_to :run, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end
end
