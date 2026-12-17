defmodule Norns.Repo.Migrations.AddFreshRunsToGoals do
  @moduledoc """
  `goals.fresh_runs`: while true, a scheduled or event run of the goal's
  subagent starts a new conversation instead of carrying on the trigger's,
  so a weeks-long goal does not grow one conversation without end. The goal
  and its status note carry what the next run needs.
  """
  use Ecto.Migration

  def change do
    alter table(:goals) do
      add :fresh_runs, :boolean, null: false, default: true
    end
  end
end
