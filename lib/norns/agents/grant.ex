defmodule Norns.Agents.Grant do
  @moduledoc """
  Permission for one Agent to ask another at a door (`Norns.Agents.Grants`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "agent_grants" do
    field :door, :string
    field :created_by, :string
    field :expires_at, :utc_datetime_usec

    belongs_to :account, Norns.Accounts.Account
    belongs_to :from_agent, Norns.Agents.Agent
    belongs_to :to_agent, Norns.Agents.Agent

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [:account_id, :from_agent_id, :to_agent_id, :door, :created_by, :expires_at])
    |> validate_required([:account_id, :from_agent_id, :to_agent_id, :door])
    |> unique_constraint([:to_agent_id, :from_agent_id, :door],
      name: :agent_grants_to_agent_id_from_agent_id_door_index,
      message: "this agent can already ask at this door"
    )
  end

  @doc "Whether the grant has expired at `now`."
  def expired?(%__MODULE__{expires_at: nil}, _now), do: false
  def expired?(%__MODULE__{expires_at: at}, now), do: DateTime.compare(at, now) != :gt
end
