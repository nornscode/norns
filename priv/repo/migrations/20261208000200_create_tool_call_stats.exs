defmodule Norns.Repo.Migrations.CreateToolCallStats do
  use Ecto.Migration

  # Tool health: one row per tool result, with the cheap numbers taken as it
  # arrives (outcome, latency, result size). Kept apart from run_events so the
  # per-tool summary is an index scan, not a JSONB walk over every event.
  def change do
    create table(:tool_call_stats) do
      add :tenant_id, references(:tenants, on_delete: :delete_all), null: false
      add :realm_id, references(:realms, on_delete: :delete_all)
      add :agent_id, references(:agents, on_delete: :delete_all)
      add :run_id, references(:runs, on_delete: :delete_all)
      add :tool_call_id, :string
      add :name, :string, null: false
      add :status, :string, null: false
      add :duration_ms, :integer
      add :result_bytes, :integer, null: false, default: 0
      add :result_tokens, :integer, null: false, default: 0
      add :context_tokens, :integer

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:tool_call_stats, [:tenant_id, :inserted_at])
    create index(:tool_call_stats, [:tenant_id, :name, :inserted_at])
    create index(:tool_call_stats, [:run_id])
  end
end
