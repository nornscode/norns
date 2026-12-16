defmodule Norns.Credentials.Credential do
  @moduledoc """
  A secret a tool may use without seeing it (`Norns.Credentials`).

  `secret` is encrypted at rest (`Norns.Connections.Vault`) and never read
  back through the API or dashboard. With `oauth_provider` set there is no
  stored secret: the gateway uses the run's caller's own token from that
  provider. `hosts` are the only hosts the secret is ever sent to.

  `agent_id` narrows which Agent's subagents may use it; nil lets any Agent
  of the Account.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "credentials" do
    field(:name, :string)
    field(:secret, :binary, redact: true)
    field(:oauth_provider, :string)
    field(:hosts, {:array, :string}, default: [])
    field(:last_used_at, :utc_datetime_usec)

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:agent, Norns.Agents.Agent)

    timestamps(type: :utc_datetime_usec)
  end

  @host ~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*(:\d{1,5})?\z/

  def changeset(credential, attrs) do
    credential
    |> cast(attrs, [:account_id, :agent_id, :name, :oauth_provider, :hosts])
    |> update_change(:hosts, fn hosts -> hosts |> Enum.map(&String.downcase(String.trim(&1))) |> Enum.uniq() end)
    |> validate_required([:account_id, :name])
    |> validate_format(:name, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/,
      message: "use lowercase letters, digits, - and _"
    )
    |> validate_format(:oauth_provider, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/)
    |> validate_hosts_present()
    |> validate_change(:hosts, fn :hosts, hosts ->
      case Enum.reject(hosts, &Regex.match?(@host, &1)) do
        [] -> []
        bad -> [hosts: "not a host name: #{Enum.join(bad, ", ")}"]
      end
    end)
    |> unique_constraint([:account_id, :name], message: "is already a credential in this account")
    |> foreign_key_constraint(:agent_id)
  end

  defp validate_hosts_present(changeset) do
    case get_field(changeset, :hosts) do
      [_ | _] -> changeset
      _ -> add_error(changeset, :hosts, "name at least one host the secret may be sent to")
    end
  end

  def kind(%__MODULE__{oauth_provider: p}) when is_binary(p), do: "oauth"
  def kind(%__MODULE__{}), do: "secret"
end
