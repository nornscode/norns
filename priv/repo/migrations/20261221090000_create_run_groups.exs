defmodule Norns.Repo.Migrations.CreateRunGroups do
  use Ecto.Migration

  # Run groups (`Norns.Runs.Groups`): a named set of runs in one Agent that
  # can be listed and cancelled together, with an optional spend cap over the
  # group's whole life. A run's children join its group.
  def change do
    create table(:run_groups) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :name, :string
      add :budget_usd, :decimal
      add :status, :string, null: false, default: "open"
      add :metadata, :map, null: false, default: %{}
      add :closed_at, :utc_datetime_usec
      add :created_by, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:run_groups, [:account_id, :agent_id])

    alter table(:runs) do
      add :group_id, references(:run_groups, on_delete: :nilify_all)
    end

    create index(:runs, [:group_id])
  end
end
