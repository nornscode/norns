defmodule Norns.Repo.Migrations.AddRolloverAtToGoals do
  use Ecto.Migration

  # A goal's standing thread starts over from its note once the history it
  # carries reaches this many estimated tokens (0: never).
  def change do
    alter table(:goals) do
      add :rollover_at, :integer, null: false, default: 30_000
    end
  end
end
