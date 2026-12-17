defmodule Norns.Goals.Milestone do
  @moduledoc """
  A checkpoint on the way to a goal: a title, the `check` that shows it is
  reached, an optional due date, and once done the evidence the subagent
  gave and the run that gave it.

  Status: `pending`; `checking` while the goal's checker judges the evidence;
  `awaiting_approval` when it `needs_approval` from a person; `done`; or
  `dropped`. `check_result` keeps the last verdict's reason.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(pending checking awaiting_approval done dropped)

  schema "goal_milestones" do
    field :position, :integer
    field :title, :string
    field :check, :string
    field :due_at, :utc_datetime_usec
    field :status, :string, default: "pending"
    field :evidence, :string
    field :completed_at, :utc_datetime_usec
    field :needs_approval, :boolean, default: false
    field :check_result, :string
    field :checked_at, :utc_datetime_usec
    field :approved_by, :string

    belongs_to :goal, Norns.Goals.Goal
    belongs_to :completed_by_run, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  def changeset(milestone, attrs) do
    milestone
    |> cast(attrs, [:goal_id, :position, :title, :check, :due_at, :status, :evidence, :completed_at, :completed_by_run_id, :needs_approval, :check_result, :checked_at, :approved_by])
    |> validate_required([:goal_id, :position, :title])
    |> validate_length(:title, max: 200)
    |> validate_inclusion(:status, @statuses)
  end
end
