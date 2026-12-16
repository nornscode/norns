defmodule Norns.Repo.Migrations.AddSelfSchedulingToTriggers do
  use Ecto.Migration

  # Subagents can schedule their own follow-ups (the `schedule` built-in).
  # Those are rows here too, told apart by `self_scheduled`:
  #
  #   * `fire_at` — the moment a one-time trigger (kind "once") fires.
  #   * `created_by_run_id` / `tool_call_id` — the run and the call that
  #     made it; unique together, so a call replayed after a crash finds
  #     the schedule it already made instead of making a second.
  #   * `reply_to` — the connection address of the run that made it, so
  #     the follow-up answers where the conversation happened.
  #
  # Names stay unique per account for the triggers people make; a subagent
  # may reuse a label ("check in") as often as it likes.
  def change do
    alter table(:triggers) do
      add :fire_at, :utc_datetime_usec
      add :self_scheduled, :boolean, null: false, default: false
      add :created_by_run_id, references(:runs, on_delete: :nilify_all)
      add :tool_call_id, :string
      add :reply_to, :map
    end

    drop unique_index(:triggers, [:account_id, :name])

    create unique_index(:triggers, [:account_id, :name],
             name: :triggers_account_id_name_index,
             where: "self_scheduled = false"
           )

    create unique_index(:triggers, [:created_by_run_id, :tool_call_id],
             where: "created_by_run_id IS NOT NULL"
           )

    create index(:triggers, [:subagent_id], where: "self_scheduled = true")
  end
end
