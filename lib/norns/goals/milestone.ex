defmodule Norns.Goals.Milestone do
  @moduledoc """
  A checkpoint on the way to a goal: a title, the `check` that shows it is
  reached, an optional due date, and once done the evidence the subagent
  gave and the run that gave it. Status `pending`, `done` or `dropped`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(pending done dropped)

  schema "goal_milestones" do
    field :position, :integer
    field :title, :string
    field :check, :string
    field :due_at, :utc_datetime_usec
    field :status, :string, default: "pending"
    field :evidence, :string
    field :completed_at, :utc_datetime_usec

    belongs_to :goal, Norns.Goals.Goal
    belongs_to :completed_by_run, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  def changeset(milestone, attrs) do
    milestone
    |> cast(attrs, [:goal_id, :position, :title, :check, :due_at, :status, :evidence, :completed_at, :completed_by_run_id])
    |> validate_required([:goal_id, :position, :title])
    |> validate_length(:title, max: 200)
    |> validate_inclusion(:status, @statuses)
  end
end
