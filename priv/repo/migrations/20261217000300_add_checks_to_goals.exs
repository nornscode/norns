defmodule Norns.Repo.Migrations.AddChecksToGoals do
  @moduledoc """
  Checks and check-ins on goals (`Norns.Goals`):

    * `goals.checker_subagent_id`: a subagent that judges each milestone the
      worker says is done, before it counts
    * `goal_milestones.needs_approval`: a person approves it too
    * `goal_milestones.check_result`, `checked_at`, `approved_by`: the last
      verdict and who approved
    * `goals.review_cron` / `review_timezone` / `review_trigger_id`: a
      standing review run on a schedule, through an ordinary trigger
  """
  use Ecto.Migration

  def change do
    alter table(:goals) do
      add :checker_subagent_id, references(:subagents, on_delete: :nilify_all)
      add :review_cron, :string
      add :review_timezone, :string
      add :review_trigger_id, references(:triggers, on_delete: :nilify_all)
    end

    create index(:goals, [:checker_subagent_id], where: "checker_subagent_id IS NOT NULL")

    alter table(:goal_milestones) do
      add :needs_approval, :boolean, null: false, default: false
      add :check_result, :text
      add :checked_at, :utc_datetime_usec
      add :approved_by, :string
    end
  end
end
