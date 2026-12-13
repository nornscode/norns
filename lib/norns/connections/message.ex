defmodule Norns.Connections.Message do
  @moduledoc """
  One message through a connection, in or out. Inbound rows are the log the
  Connections page shows (and the queue for a conversation that is busy);
  outbound rows are what core asked a gateway to send, kept `pending` until
  the gateway says it went, so a reply made while no gateway was connected
  is sent when one joins.

  Inbound statuses: `started` (began or joined a run), `queued` (the
  conversation was busy; sent when its run ends), `unrouted` (no channel of
  any Agent matched), `refused` (Norns refused it), `duplicate` is never
  stored (the unique index drops a redelivery). Outbound: `pending`, `sent`,
  `failed`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "connection_messages" do
    field(:direction, :string)
    field(:status, :string)
    field(:external_id, :string)
    field(:address, :map, default: %{})
    field(:text, :string)
    field(:detail, :string)
    field(:channel, :string)
    field(:conversation_key, :string)

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:connection, Norns.Connections.Connection)
    belongs_to(:agent, Norns.Agents.Agent)
    belongs_to(:subagent, Norns.Subagents.Subagent)
    belongs_to(:run, Norns.Runs.Run)

    timestamps(type: :utc_datetime_usec)
  end

  @fields [
    :account_id,
    :connection_id,
    :direction,
    :status,
    :external_id,
    :address,
    :text,
    :detail,
    :channel,
    :conversation_key,
    :agent_id,
    :subagent_id,
    :run_id
  ]

  def changeset(message, attrs) do
    message
    |> cast(attrs, @fields)
    |> validate_required([:account_id, :connection_id, :direction, :status])
    |> validate_inclusion(:direction, ~w(in out))
    |> update_change(:detail, &(&1 && String.slice(&1, 0, 250)))
    |> update_change(:external_id, &(&1 && String.slice(&1, 0, 250)))
    |> unique_constraint(:external_id, name: :connection_messages_external_id_index)
  end
end
