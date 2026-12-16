defmodule Norns.Repo.Migrations.AddWorkersToAgents do
  use Ecto.Migration

  # Who may serve an Agent's runs: "own" (workers whose key or join names
  # it) or "shared" (also the account's shared workers).
  def change do
    alter table(:agents) do
      add :workers, :string, null: false, default: "own"
    end
  end
end
