defmodule Norns.Goals.Goal do
  @moduledoc """
  What a subagent is working toward over many runs (`Norns.Goals`).

  `target` says what done looks like and `done_when` lists the checks that
  prove it. `metric` is an optional number to move (a name, a unit, a
  target and which way is better) and `metric_value` its latest reading.
  `fresh_runs` (default true): scheduled and event runs start a new
  conversation rather than carrying on the trigger's (`Norns.Triggers`).
  `rollover_at` (default 30,000; 0 is never): when a run starts in the
  subagent's conversation and its last call carried this many input tokens
  or more (the provider's count, else a guess from the messages), the run starts over from the goal and its note,
  keeping only the last few messages (`Norns.Subagents.Process`). Weeks of
  history otherwise ride along on every step of every run.

  `status_note` is the short note the subagent keeps on where things stand;
  every version is kept as a `note` entry.

  Status: `active` (runs work on it), `paused`, `done`, `abandoned` or
  `missed` (its deadline passed). A subagent has at most one active or
  paused goal.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(active paused done abandoned missed)
  @open ~w(active paused)

  schema "goals" do
    field :title, :string
    field :target, :string
    field :done_when, {:array, :string}, default: []
    field :metric, :map
    field :metric_value, :float
    field :deadline, :utc_datetime_usec
    field :budget_usd, :decimal
    field :fresh_runs, :boolean, default: true
    field :rollover_at, :integer, default: 30_000
    field :review_cron, :string
    field :review_timezone, :string
    field :public_token, :string
    field :public_tools, {:array, :string}, default: []
    field :status, :string, default: "active"
    field :status_note, :string
    field :note_version, :integer, default: 0
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :created_by, :string

    belongs_to :account, Norns.Accounts.Account
    belongs_to :agent, Norns.Agents.Agent
    belongs_to :subagent, Norns.Subagents.Subagent
    # Judges each milestone the subagent says is done (`milestone_verdict`).
    belongs_to :checker_subagent, Norns.Subagents.Subagent
    belongs_to :review_trigger, Norns.Triggers.Trigger
    has_many :milestones, Norns.Goals.Milestone, preload_order: [asc: :position, asc: :id]

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses
  def open_statuses, do: @open

  @doc "Whether runs still work on the goal (active or paused)."
  def open?(%__MODULE__{status: status}), do: status in @open

  @fields [:title, :target, :done_when, :metric, :deadline, :budget_usd, :fresh_runs, :rollover_at, :status, :status_note, :checker_subagent_id, :review_cron, :review_timezone, :public_tools]

  def create_changeset(goal, attrs) do
    goal
    |> cast(decode_metric(attrs), [:account_id, :agent_id, :subagent_id, :created_by | @fields])
    |> validate_required([:account_id, :agent_id, :subagent_id])
    |> validate()
    |> put_change(:started_at, DateTime.utc_now())
  end

  def update_changeset(goal, attrs) do
    goal
    |> cast(decode_metric(attrs), @fields)
    |> validate()
    |> put_finished()
  end

  # Some MCP clients send an object argument as its JSON text.
  defp decode_metric(attrs) when is_map(attrs) do
    Enum.reduce(["metric", :metric], attrs, fn key, acc ->
      case acc do
        %{^key => text} when is_binary(text) ->
          case Jason.decode(text) do
            {:ok, map} when is_map(map) -> Map.put(acc, key, map)
            _ -> acc
          end

        _ ->
          acc
      end
    end)
  end

  defp decode_metric(attrs), do: attrs

  defp validate(changeset) do
    changeset
    |> validate_required([:title, :target])
    |> validate_length(:title, max: 200)
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:budget_usd, greater_than: 0)
    |> validate_number(:rollover_at, greater_than_or_equal_to: 0)
    |> validate_change(:metric, &validate_metric/2)
    |> validate_change(:review_cron, fn :review_cron, cron ->
      case Oban.Cron.Expression.parse(cron) do
        {:ok, _} -> []
        _ -> [review_cron: "is not a valid cron expression"]
      end
    end)
    |> unique_constraint(:subagent_id,
      name: :goals_one_open_per_subagent,
      message: "already has an open goal; finish or abandon it first"
    )
  end

  defp validate_metric(:metric, nil), do: []

  defp validate_metric(:metric, metric) when is_map(metric) do
    name = metric["name"] || metric[:name]
    direction = metric["direction"] || metric[:direction] || "up"
    target = metric["target"] || metric[:target]

    cond do
      not (is_binary(name) and name != "") -> [metric: "needs a name"]
      direction not in ["up", "down"] -> [metric: "direction must be up or down"]
      not (is_nil(target) or is_number(target)) -> [metric: "target must be a number"]
      not (is_nil(metric["start"] || metric[:start]) or is_number(metric["start"] || metric[:start])) -> [metric: "start must be a number"]
      not (is_nil(metric["hold_days"] || metric[:hold_days]) or (is_integer(metric["hold_days"] || metric[:hold_days]) and (metric["hold_days"] || metric[:hold_days]) > 0)) ->
        [metric: "hold_days must be a whole number of days"]
      not (is_nil(metric["kind"] || metric[:kind]) or (metric["kind"] || metric[:kind]) in Norns.Goals.metric_kinds()) ->
        [metric: "kind must be one of #{Enum.join(Norns.Goals.metric_kinds(), ", ")}"]
      (metric["kind"] || metric[:kind]) == "hold" and is_nil(metric["hold_days"] || metric[:hold_days]) -> [metric: "a hold metric needs hold_days"]
      not (is_nil(metric["period"] || metric[:period]) or (metric["period"] || metric[:period]) in ["week", "month"]) -> [metric: "period must be week or month"]
      true -> []
    end
  end

  defp validate_metric(:metric, _), do: [metric: "must be an object"]

  defp put_finished(changeset) do
    case fetch_change(changeset, :status) do
      {:ok, status} when status in @open -> put_change(changeset, :finished_at, nil)
      {:ok, _closed} -> put_change(changeset, :finished_at, DateTime.utc_now())
      :error -> changeset
    end
  end
end
