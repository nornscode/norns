defmodule Norns.OAuth.Provider do
  @moduledoc """
  An OAuth app an Account registers once per service (`google`, `github`, or
  a custom one), so people can sign their own accounts in from a
  conversation. `client_secret` is encrypted with `Norns.Connections.Vault`
  and never read back. `agent_id` keeps it to one Agent; nil lets every
  Agent of the Account use it. See `docs/user-oauth.md`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "oauth_providers" do
    field(:name, :string)
    field(:preset, :string)
    field(:authorize_url, :string)
    field(:token_url, :string)
    field(:userinfo_url, :string)
    field(:client_id, :string)
    field(:client_secret, :binary, redact: true)
    field(:scopes, {:array, :string}, default: [])
    field(:auth_params, :map, default: %{})

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:agent, Norns.Agents.Agent)

    timestamps(type: :utc_datetime_usec)
  end

  @fields [
    :account_id,
    :agent_id,
    :name,
    :preset,
    :authorize_url,
    :token_url,
    :userinfo_url,
    :client_id,
    :scopes,
    :auth_params
  ]

  def changeset(provider, attrs) do
    provider
    |> cast(attrs, @fields)
    |> apply_preset()
    |> validate_required([:account_id, :name, :authorize_url, :token_url, :client_id])
    |> validate_format(:name, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/,
      message: "use lowercase letters, digits, - and _"
    )
    |> validate_url(:authorize_url)
    |> validate_url(:token_url)
    |> validate_url(:userinfo_url)
    |> unique_constraint([:account_id, :name], message: "is already an OAuth app in this account")
    |> foreign_key_constraint(:agent_id)
  end

  # A preset fills in what the caller left out; anything given wins.
  defp apply_preset(changeset) do
    case Norns.OAuth.Presets.get(get_field(changeset, :preset)) do
      nil ->
        if get_field(changeset, :preset),
          do:
            add_error(
              changeset,
              :preset,
              "unknown; use one of #{Enum.join(Norns.OAuth.Presets.names(), ", ")}"
            ),
          else: changeset

      preset ->
        Enum.reduce(preset, changeset, fn {key, value}, cs ->
          case get_field(cs, key) do
            empty when empty in [nil, [], %{}] -> put_change(cs, key, value)
            _ -> cs
          end
        end)
    end
  end

  defp validate_url(changeset, field) do
    validate_change(changeset, field, fn ^field, url ->
      case URI.parse(url) do
        %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> []
        # Plain http only for a local test provider.
        %URI{scheme: "http", host: host} when host in ["localhost", "127.0.0.1"] -> []
        _ -> [{field, "must be an https URL"}]
      end
    end)
  end
end
