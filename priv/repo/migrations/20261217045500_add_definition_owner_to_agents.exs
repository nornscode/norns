defmodule Norns.Repo.Migrations.AddDefinitionOwnerToAgents do
  use Ecto.Migration

  # Where an Agent's definition is edited: "code" (an app pushes it at
  # boot) or "norns" (the dashboard or MCP). A code push to a norns-owned
  # definition is skipped, so an app restart can't undo an edit.
  def change do
    alter table(:agents) do
      add :definition_owner, :string, null: false, default: "code"
    end
  end
end
