defmodule Norns.Repo.Migrations.OneActiveRunPerConversation do
  @moduledoc """
  At most one pending, running or waiting run per conversation
  (`Norns.Runs.ActiveRuns`). Staged: release only after steer ends the old
  run before inserting its successor and `start_run` answers a conflict as
  busy (`docs/run-recovery.md`).

  Refuses to run while duplicates exist, rather than choosing a winner.
  First, on the running node (`bin/norns remote`), review
  `plans = Norns.Release.audit_active_runs()` and apply them with
  `Norns.Release.reconcile_active_runs(apply: true, plans: plans)`.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  alias Norns.Runs.ActiveRuns

  def up do
    case ActiveRuns.duplicate_count() do
      0 ->
        # A concurrent build that failed leaves an invalid index behind,
        # which IF NOT EXISTS would then keep.
        if ActiveRuns.invalid_index?(), do: execute(ActiveRuns.drop_index_sql(concurrently: true))
        execute(ActiveRuns.create_index_sql(concurrently: true))

      n ->
        raise "#{n} conversation(s) have more than one active run. On the running node " <>
                "(bin/norns remote), review plans = Norns.Release.audit_active_runs() and apply them with " <>
                "Norns.Release.reconcile_active_runs(apply: true, plans: plans) first."
    end
  end

  def down do
    execute(ActiveRuns.drop_index_sql(concurrently: true))
  end
end
