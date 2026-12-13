defmodule Norns.Repo.Migrations.CreateConnections do
  use Ecto.Migration

  def change do
    create table(:connections) do
      add(:account_id, references(:accounts, on_delete: :delete_all), null: false)
      # nil: any agent of the account may bind it.
      add(:agent_id, references(:agents, on_delete: :delete_all))
      add(:name, :string, null: false)
      add(:connector, :string, null: false)
      add(:config, :map, null: false, default: %{})
      add(:secrets, :binary)
      add(:secret_names, {:array, :string}, null: false, default: [])
      add(:enabled, :boolean, null: false, default: true)
      add(:status, :string, null: false, default: "waiting")
      add(:status_detail, :string)
      add(:status_at, :utc_datetime_usec)
      add(:identity, :string)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:connections, [:account_id, :name]))

    create table(:connection_messages) do
      add(:account_id, references(:accounts, on_delete: :delete_all), null: false)
      add(:connection_id, references(:connections, on_delete: :delete_all), null: false)
      add(:direction, :string, null: false)
      add(:status, :string, null: false)
      add(:external_id, :string)
      add(:address, :map, null: false, default: %{})
      add(:text, :text)
      add(:detail, :string)
      add(:channel, :string)
      add(:conversation_key, :string)
      add(:agent_id, references(:agents, on_delete: :nilify_all))
      add(:subagent_id, references(:subagents, on_delete: :nilify_all))
      add(:run_id, references(:runs, on_delete: :nilify_all))

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:connection_messages, [:connection_id, :inserted_at]))
    create(index(:connection_messages, [:connection_id, :direction, :status]))
    create(index(:connection_messages, [:run_id]))

    create(
      unique_index(:connection_messages, [:connection_id, :direction, :external_id],
        where: "external_id IS NOT NULL",
        name: :connection_messages_external_id_index
      )
    )
  end
end
