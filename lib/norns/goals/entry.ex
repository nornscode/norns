defmodule Norns.Goals.Entry do
  @moduledoc """
  One dated change to a goal: its log. Kinds:

    * `created` — the goal as first set
    * `note` — a new status note (`%{"text", "version"}`)
    * `metric` — a metric reading (`%{"value"}`)
    * `milestone` — a milestone done, added or dropped
      (`%{"milestone_id", "title", "action", "evidence"?}`)
    * `status` — the goal's status changed (`%{"from", "to", "reason"?}`)
    * `edit` — a person changed the goal's fields (`%{"fields"}`)
    * `budget` — spend passed 50%, 80% or 100% of the budget
    * `check` — the checker's verdict on a milestone (`%{"milestone_id", "pass", "reason"}`)
    * `review` — a review the subagent wrote (`%{"text"}`)
    * `report` — a progress report for people (`%{"text"}`): what got done,
      what waits on them, what is blocked. The goal page shows the latest.

  `run_id` and `tool_call_id` name the call that made it, when a subagent
  did; `by` names a person or key otherwise.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(created note metric milestone status edit budget check review report)

  schema "goal_entries" do
    field :kind, :string
    field :data, :map, default: %{}
    field :tool_call_id, :string
    field :by, :string
    field :inserted_at, :utc_datetime_usec

    belongs_to :goal, Norns.Goals.Goal
    belongs_to :run, Norns.Runs.Run
  end

  def kinds, do: @kinds

  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:goal_id, :kind, :data, :run_id, :tool_call_id, :by])
    |> validate_required([:goal_id, :kind])
    |> validate_inclusion(:kind, @kinds)
    |> put_change(:inserted_at, DateTime.utc_now())
    |> unique_constraint([:run_id, :tool_call_id, :kind], name: :goal_entries_run_id_tool_call_id_kind_index)
  end
end
