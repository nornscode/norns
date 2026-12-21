defmodule Norns.Events.Event do
  @moduledoc """
  One event in an account's log (`Norns.Events`): a name, a payload, and who
  published it. `source` is `"api"` (`POST /api/v2/events`), `"core"` (Norns
  itself, e.g. `goal.report`) or `"agent"` (a subagent's `publish`, with the
  Agent and run).
  """

  use Ecto.Schema

  schema "events" do
    field :name, :string
    field :payload, :map, default: %{}
    field :source, :string
    field :tool_call_id, :string
    field :inserted_at, :utc_datetime_usec, read_after_writes: true

    belongs_to :account, Norns.Accounts.Account
    belongs_to :agent, Norns.Agents.Agent
    belongs_to :run, Norns.Runs.Run
    has_many :deliveries, Norns.Events.Delivery
  end
end
