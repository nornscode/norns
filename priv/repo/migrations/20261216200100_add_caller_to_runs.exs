defmodule Norns.Repo.Migrations.AddCallerToRuns do
  use Ecto.Migration

  # Who a run acts for (Norns.Runs.Caller), stamped by the server. Old runs
  # keep an empty map: their origin was not always server-built.
  def change do
    alter table(:runs) do
      add(:caller, :map, null: false, default: %{})
    end
  end
end
