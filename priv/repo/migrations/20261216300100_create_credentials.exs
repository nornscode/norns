defmodule Norns.Repo.Migrations.CreateCredentials do
  use Ecto.Migration

  def change do
    create table(:credentials) do
      add(:account_id, references(:accounts, on_delete: :delete_all), null: false)
      # nil: any agent of the account may use it.
      add(:agent_id, references(:agents, on_delete: :delete_all))
      add(:name, :string, null: false)
      # Encrypted with Norns.Connections.Vault; nil for an OAuth credential.
      add(:secret, :binary)
      # Set: the secret is the run's caller's own token from this provider.
      add(:oauth_provider, :string)
      add(:hosts, {:array, :string}, null: false, default: [])
      add(:last_used_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:credentials, [:account_id, :name]))
  end
end
