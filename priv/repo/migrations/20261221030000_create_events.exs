defmodule Norns.Repo.Migrations.CreateEvents do
  use Ecto.Migration

  # The account's event log (`Norns.Events`): every event published, by the
  # API, core or an Agent's `publish`, and one delivery row per event trigger
  # it reached, so an event that meets a busy conversation waits instead of
  # being dropped.
  def change do
    create table(:events) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :payload, :map, null: false, default: %{}
      add :source, :string, null: false
      add :agent_id, references(:agents, on_delete: :nilify_all)
      add :run_id, references(:runs, on_delete: :nilify_all)
      add :tool_call_id, :string

      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:events, [:account_id, :inserted_at])
    create unique_index(:events, [:run_id, :tool_call_id], where: "tool_call_id IS NOT NULL")

    create table(:event_deliveries) do
      add :event_id, references(:events, on_delete: :delete_all), null: false
      add :trigger_id, references(:triggers, on_delete: :nilify_all)
      add :status, :string, null: false, default: "pending"
      add :run_id, references(:runs, on_delete: :nilify_all)
      add :attempts, :integer, null: false, default: 0
      add :last_error, :string
      add :delivered_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:event_deliveries, [:event_id])
    create index(:event_deliveries, [:status])
  end
end
