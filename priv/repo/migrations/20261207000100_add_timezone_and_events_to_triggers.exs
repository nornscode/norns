defmodule Norns.Repo.Migrations.AddTimezoneAndEventsToTriggers do
  use Ecto.Migration

  # A trigger is either a schedule (cron, read in `timezone`) or an event
  # subscription (`event`, optionally narrowed by `event_filter`). Existing
  # rows are schedules in UTC, which is what they have always been.
  def change do
    alter table(:triggers) do
      add :kind, :string, null: false, default: "schedule"
      add :timezone, :string, null: false, default: "Etc/UTC"
      add :event, :string
      add :event_filter, :map, null: false, default: %{}
    end

    execute "ALTER TABLE triggers ALTER COLUMN cron DROP NOT NULL",
            "ALTER TABLE triggers ALTER COLUMN cron SET NOT NULL"

    create index(:triggers, [:tenant_id, :event], where: "kind = 'event'")
  end
end
