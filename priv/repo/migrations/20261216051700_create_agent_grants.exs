defmodule Norns.Repo.Migrations.CreateAgentGrants do
  use Ecto.Migration

  # Who may ask whom: a grant lets `from_agent` ask `to_agent` at one of its
  # declared doors (`ask_agent` built-in). Same account only for now.
  # Revoking deletes the row.
  def change do
    create table(:agent_grants) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :from_agent_id, references(:agents, on_delete: :delete_all), null: false
      add :to_agent_id, references(:agents, on_delete: :delete_all), null: false
      add :door, :string, null: false
      add :created_by, :string
      add :expires_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:agent_grants, [:to_agent_id, :from_agent_id, :door])
    create index(:agent_grants, [:from_agent_id])
  end
end
