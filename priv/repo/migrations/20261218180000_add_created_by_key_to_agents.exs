defmodule Norns.Repo.Migrations.AddCreatedByKeyToAgents do
  use Ecto.Migration

  # The creator key (scope `agents: "created"`) that made an Agent. Such a
  # key sees and changes only the Agents it made. Revoking the key leaves
  # its Agents to the account's admin keys.
  def change do
    alter table(:agents) do
      add :created_by_key_id, references(:api_keys, on_delete: :nilify_all)
    end

    create index(:agents, [:created_by_key_id])
  end
end
