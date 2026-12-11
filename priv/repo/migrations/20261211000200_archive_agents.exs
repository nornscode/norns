defmodule Norns.Repo.Migrations.ArchiveAgents do
  use Ecto.Migration

  # An agent that held subagents can't be deleted (its runs are the log), so
  # it is archived instead: hidden from lists and counts, runs kept.
  def change do
    alter table(:agents) do
      add :archived_at, :utc_datetime_usec
    end
  end
end
