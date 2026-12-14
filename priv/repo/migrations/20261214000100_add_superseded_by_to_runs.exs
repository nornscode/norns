defmodule Norns.Repo.Migrations.AddSupersededByToRuns do
  use Ecto.Migration

  # A run a newer message superseded (input policy `steer`) names the run
  # that took over, so a client holding the old id can follow it.
  def change do
    alter table(:runs) do
      add :superseded_by_run_id, references(:runs, on_delete: :nilify_all)
    end
  end
end
