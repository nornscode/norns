defmodule Norns.Repo.Migrations.CreateRealmVersions do
  use Ecto.Migration

  # A realm's agents can be declared in one definition (subagents and
  # channels) and pushed whole. Each push that changes something is a
  # numbered version with a diff. Agents carry the version they were last
  # declared in, and runs the version their agent was on, so "what changed
  # before this went wrong" has an answer. `family` groups agents that are
  # copies of one shape (one per Signal group), drawn as one node.
  def change do
    create table(:realm_versions) do
      add :tenant_id, references(:tenants, on_delete: :delete_all), null: false
      add :realm_id, references(:realms, on_delete: :delete_all), null: false
      add :number, :integer, null: false
      add :definition, :map, null: false
      add :diff, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:realm_versions, [:realm_id, :number])

    alter table(:agents) do
      add :family, :string
      add :definition_version, :integer
    end

    alter table(:runs) do
      add :definition_version, :integer
    end
  end
end
