defmodule Norns.Repo.Migrations.AddModelKeysToAgents do
  use Ecto.Migration

  # An Agent's own model keys (bring your own key): provider => the name of
  # a credential holding the key. Its LLM tasks carry a stand-in for it, so
  # shared workers call the model on the Agent's key, not the operator's.
  def change do
    alter table(:agents) do
      add :model_keys, :map, null: false, default: %{}
    end
  end
end
