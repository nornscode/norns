defmodule Norns.Repo.Migrations.AddRoleToAgents do
  use Ecto.Migration

  # An agent's role in its constellation is worked out from the realm's agent
  # graph (who may launch it, who has). `role` pins it when that guess is
  # wrong: "entry_point" or "subagent". NULL means work it out.
  def change do
    alter table(:agents) do
      add :role, :string
    end
  end
end
