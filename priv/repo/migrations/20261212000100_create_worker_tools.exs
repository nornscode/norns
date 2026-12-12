defmodule Norns.Repo.Migrations.CreateWorkerTools do
  use Ecto.Migration

  # The tools each connected worker advertised, kept after it leaves, so the
  # tools page can list a tool whose worker is away and say since when.
  def change do
    create table(:worker_tools) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :worker_id, :string, null: false
      add :name, :string, null: false
      add :pack, :string
      add :description, :text, null: false, default: ""
      add :input_schema, :map, null: false, default: %{}
      add :side_effect, :boolean, null: false, default: false
      add :definition_hash, :string, null: false
      add :gard_id, :integer
      add :agent_ids, {:array, :integer}
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
    end

    create unique_index(:worker_tools, [:account_id, :worker_id, :name])
    create index(:worker_tools, [:account_id, :last_seen_at])
  end
end
