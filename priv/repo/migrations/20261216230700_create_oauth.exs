defmodule Norns.Repo.Migrations.CreateOauth do
  use Ecto.Migration

  def change do
    # An OAuth app an Account registers once per service, so people can sign
    # their own accounts in from a conversation (docs/user-oauth.md).
    create table(:oauth_providers) do
      add(:account_id, references(:accounts, on_delete: :delete_all), null: false)
      # nil: every Agent of the Account may use it.
      add(:agent_id, references(:agents, on_delete: :delete_all))
      add(:name, :string, null: false)
      add(:preset, :string)
      add(:authorize_url, :string, null: false)
      add(:token_url, :string, null: false)
      add(:userinfo_url, :string)
      add(:client_id, :string, null: false)
      add(:client_secret, :binary)
      add(:scopes, {:array, :string}, null: false, default: [])
      add(:auth_params, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:oauth_providers, [:account_id, :name]))

    # One person's tokens for one app, on one Agent.
    create table(:oauth_grants) do
      add(:account_id, references(:accounts, on_delete: :delete_all), null: false)
      add(:agent_id, references(:agents, on_delete: :delete_all), null: false)
      add(:provider_id, references(:oauth_providers, on_delete: :delete_all), null: false)
      # The run's verified principal (Norns.Runs.Caller), e.g. "slack-acme:U123".
      add(:person_id, :string, null: false)
      add(:person_name, :string)
      # The account signed in at the provider, e.g. "dana@gmail.com".
      add(:identity, :string)
      add(:tokens, :binary)
      add(:scopes, {:array, :string}, null: false, default: [])
      add(:expires_at, :utc_datetime_usec)
      add(:status, :string, null: false, default: "active")
      add(:status_detail, :string)
      add(:last_used_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:oauth_grants, [:agent_id, :provider_id, :person_id]))
    create(index(:oauth_grants, [:account_id]))
  end
end
