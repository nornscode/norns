defmodule Norns.Runs.Group do
  @moduledoc """
  A run group: a named set of runs in one Agent, listed, capped and cancelled
  together (`Norns.Runs.Groups`).

  Statuses:

    * `open` — new runs may join.
    * `closed` — no new runs; runs under way finish.
    * `over_budget` — the group's spend reached `budget_usd`; no new runs,
      and every run in it fails at its next LLM call. Raising the budget
      reopens it.
    * `cancelled` — no new runs, and the runs under way were cancelled.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(open closed over_budget cancelled)

  schema "run_groups" do
    field :name, :string
    field :budget_usd, :decimal
    field :status, :string, default: "open"
    field :metadata, :map, default: %{}
    field :closed_at, :utc_datetime_usec
    field :created_by, :string

    belongs_to :account, Norns.Accounts.Account
    belongs_to :agent, Norns.Agents.Agent
    has_many :runs, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  def changeset(group, attrs) do
    group
    |> cast(attrs, [:account_id, :agent_id, :name, :budget_usd, :status, :metadata, :closed_at, :created_by])
    |> validate_required([:account_id, :agent_id, :status])
    |> validate_length(:name, max: 200)
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:budget_usd, greater_than: 0)
    |> foreign_key_constraint(:agent_id)
  end
end
