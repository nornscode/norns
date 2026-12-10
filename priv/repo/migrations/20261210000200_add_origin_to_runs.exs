defmodule Norns.Repo.Migrations.AddOriginToRuns do
  use Ecto.Migration

  # What started a run. `origin_run_id` is the run that caused it (a
  # launch_agent parent, or a run whose tool called the API), kept apart from
  # `parent_run_id`, which is lineage with rules of its own (depth, busy,
  # reattach). `origin` says how: kind, and the trigger, hook, key or source.
  # Runs from before this have an empty origin.
  def change do
    alter table(:runs) do
      add :origin_run_id, references(:runs, on_delete: :nilify_all)
      add :origin, :map, null: false, default: %{}
    end

    create index(:runs, [:origin_run_id])
  end
end
