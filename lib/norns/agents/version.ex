defmodule Norns.Agents.Version do
  @moduledoc "One pushed definition of an agent's subagents, numbered, with what changed from the one before."

  use Ecto.Schema

  schema "agent_versions" do
    field :number, :integer
    field :definition, :map
    field :diff, :map, default: %{}

    belongs_to :account, Norns.Accounts.Account
    belongs_to :agent, Norns.Agents.Agent

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
