defmodule Norns.Repo.Migrations.AddPauseAndSpendCapsToAgents do
  use Ecto.Migration

  # Pause an Agent (nothing new starts; triggers, hooks and connections hold
  # their messages) and cap what it may spend per UTC hour and UTC day.
  # `paused_until` is set when a spend cap paused it: the end of the window
  # that tripped, when it resumes on its own.
  #
  # Messages that arrive at a hook while its Agent is paused wait in
  # `held_messages` and are delivered on resume. Connections already queue
  # in `connection_messages`.
  def change do
    alter table(:agents) do
      add :paused_at, :utc_datetime_usec
      add :paused_reason, :string
      add :paused_until, :utc_datetime_usec
      add :hourly_cap_usd, :decimal
      add :daily_cap_usd, :decimal
    end

    create table(:held_messages) do
      add :account_id, references(:accounts, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :subagent_id, references(:subagents, on_delete: :delete_all), null: false
      add :content, :text, null: false
      add :opts, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:held_messages, [:agent_id, :id])
  end
end
