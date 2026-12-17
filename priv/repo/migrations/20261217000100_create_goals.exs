defmodule Norns.Repo.Migrations.CreateGoals do
  @moduledoc """
  Goals (`Norns.Goals`): what a subagent is working toward over days or
  weeks, its milestones, and a dated record of every change to it.

  A subagent has at most one active goal. Runs of that subagent carry the
  goal's id, so a goal's runs and spend are one indexed query.
  """
  use Ecto.Migration

  def change do
    create table(:goals) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :subagent_id, references(:subagents, on_delete: :delete_all), null: false
      add :title, :string, null: false
      add :target, :text, null: false
      add :done_when, {:array, :text}, null: false, default: []
      # %{"name", "unit", "target", "direction" => "up" | "down"}; nil for none
      add :metric, :map
      add :metric_value, :float
      add :deadline, :utc_datetime_usec
      add :budget_usd, :decimal
      add :status, :string, null: false, default: "active"
      add :status_note, :text
      add :note_version, :integer, null: false, default: 0
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      add :created_by, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:goals, [:agent_id])
    create unique_index(:goals, [:subagent_id], where: "status IN ('active', 'paused')", name: :goals_one_open_per_subagent)

    create table(:goal_milestones) do
      add :goal_id, references(:goals, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :title, :string, null: false
      add :check, :text
      add :due_at, :utc_datetime_usec
      add :status, :string, null: false, default: "pending"
      add :evidence, :text
      add :completed_at, :utc_datetime_usec
      add :completed_by_run_id, references(:runs, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec)
    end

    create index(:goal_milestones, [:goal_id, :position])

    # The goal's own log: notes, metric readings, milestone and status
    # changes, each with the run and tool call that made it (unique, so a
    # call replayed after a crash records nothing twice).
    create table(:goal_entries) do
      add :goal_id, references(:goals, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :data, :map, null: false, default: %{}
      add :run_id, references(:runs, on_delete: :nilify_all)
      add :tool_call_id, :string
      add :by, :string

      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:goal_entries, [:goal_id, :inserted_at])
    create unique_index(:goal_entries, [:run_id, :tool_call_id, :kind], where: "tool_call_id IS NOT NULL")

    alter table(:runs) do
      add :goal_id, references(:goals, on_delete: :nilify_all)
    end

    create index(:runs, [:goal_id], where: "goal_id IS NOT NULL")
  end
end
