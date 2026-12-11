defmodule Norns.Repo.Migrations.ArchiveAgents do
  use Ecto.Migration

  # An agent that held subagents can't be deleted (its runs are the log), so
  # it is archived instead: hidden from lists and counts, runs kept.
  #
  # Was 20261211000200, which collided with norns-cloud's own migration of
  # that version. A database that ran it under the old number already has
  # the column, hence the if_not_exists.
  def up do
    alter table(:agents) do
      add_if_not_exists :archived_at, :utc_datetime_usec
    end
  end

  def down do
    alter table(:agents) do
      remove_if_exists :archived_at, :utc_datetime_usec
    end
  end
end
