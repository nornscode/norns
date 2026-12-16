defmodule Norns.OAuth.Grant do
  @moduledoc """
  One person's sign-in to one account at one OAuth app, on one Agent. A
  person may have several (work and personal Google), one per `identity`;
  the oldest active one is their default. `person_id` is the
  verified principal of the run that asked (`Norns.Runs.Caller`), such as
  `"slack-acme:U123"`. `tokens` holds the access and refresh tokens,
  encrypted; `identity` is the account signed in at the provider
  (`dana@gmail.com`).

  `status` is `active`, `error` (a refresh failed; the person must sign in
  again) or `revoked`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(active error revoked)

  schema "oauth_grants" do
    field(:person_id, :string)
    field(:person_name, :string)
    field(:identity, :string)
    field(:tokens, :binary, redact: true)
    field(:scopes, {:array, :string}, default: [])
    field(:expires_at, :utc_datetime_usec)
    field(:status, :string, default: "active")
    field(:status_detail, :string)
    field(:last_used_at, :utc_datetime_usec)

    belongs_to(:account, Norns.Accounts.Account)
    belongs_to(:agent, Norns.Agents.Agent)
    belongs_to(:provider, Norns.OAuth.Provider)

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [
      :account_id,
      :agent_id,
      :provider_id,
      :person_id,
      :person_name,
      :identity,
      :tokens,
      :scopes,
      :expires_at,
      :status,
      :status_detail,
      :last_used_at
    ])
    |> validate_required([:account_id, :agent_id, :provider_id, :person_id])
    |> validate_inclusion(:status, @statuses)
    |> update_change(:status_detail, &(&1 && String.slice(&1, 0, 250)))
    |> update_change(:identity, &(&1 && String.slice(&1, 0, 200)))
    |> unique_constraint([:agent_id, :provider_id, :person_id, :identity],
      name: :oauth_grants_person_identity_index
    )
  end
end
