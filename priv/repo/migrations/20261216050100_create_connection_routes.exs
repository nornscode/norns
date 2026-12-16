defmodule Norns.Repo.Migrations.CreateConnectionRoutes do
  use Ecto.Migration

  def change do
    create table(:connection_routes) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :connection_id, references(:connections, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :subagent, :string, null: false
      add :match, :map, null: false, default: %{}
      add :conversation, :string, null: false, default: "thread"

      timestamps(type: :utc_datetime_usec)
    end

    create index(:connection_routes, [:connection_id])
    create index(:connection_routes, [:agent_id])
  end
end
