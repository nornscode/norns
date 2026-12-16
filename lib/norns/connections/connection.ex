defmodule Norns.Connections.Connection do
  @moduledoc """
  One configured identity on a messaging service: a Slack workspace install,
  a Telegram bot, a phone number. An Account sets it up once; any of its
  Agents can then route that connection's messages to a front door by naming
  it in a channel of their definition (`Norns.Connections.Router`).

  `connector` names the code that speaks the service (`"slack"`); a gateway
  worker that serves that connector holds the listener open
  (`Norns.Connections.Gateways`). `config` is what the connector needs that
  is not secret. `secrets` is encrypted at rest (`Norns.Connections.Vault`)
  and never read back through the API or dashboard: `secret_names` says
  which are set.

  `hosted` marks a connection the app Norns runs in holds itself
  (`Norns.Connections.Host`); worker gateways leave it alone.

  `agent_id` narrows which Agent may bind it; nil lets any Agent of the
  Account bind it, and then only a gateway serving every agent may run it.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(waiting listening error)

  schema "connections" do
    field(:name, :string)
    field(:connector, :string)
    field(:config, :map, default: %{})
    field(:secrets, :binary, redact: true)
    field(:secret_names, {:array, :string}, default: [])
    field(:enabled, :boolean, default: true)
    field(:hosted, :boolean, default: false)
    field(:status, :string, default: "waiting")
    field(:status_detail, :string)
    field(:status_at, :utc_datetime_usec)
    field(:identity, :string)

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:agent, Norns.Agents.Agent)

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  def changeset(connection, attrs) do
    connection
    |> cast(attrs, [:account_id, :agent_id, :name, :connector, :config, :enabled, :hosted])
    |> validate_required([:account_id, :name, :connector])
    |> validate_format(:name, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/,
      message: "use lowercase letters, digits, - and _"
    )
    |> validate_format(:connector, ~r/\A[a-z0-9][a-z0-9_.-]{0,62}\z/)
    |> validate_hosted()
    |> unique_constraint([:account_id, :name], message: "is already a connection in this account")
    |> foreign_key_constraint(:agent_id)
  end

  defp validate_hosted(changeset) do
    if get_field(changeset, :hosted) and
         not Norns.Connections.Host.hosts?(get_field(changeset, :connector)) do
      add_error(changeset, :hosted, "nothing here hosts this connector")
    else
      changeset
    end
  end

  def status_changeset(connection, attrs) do
    connection
    |> cast(attrs, [:status, :status_detail, :identity])
    |> validate_inclusion(:status, @statuses)
    |> update_change(:status_detail, &(&1 && String.slice(&1, 0, 250)))
    |> update_change(:identity, &(&1 && String.slice(&1, 0, 120)))
    |> put_change(:status_at, DateTime.utc_now())
  end
end
