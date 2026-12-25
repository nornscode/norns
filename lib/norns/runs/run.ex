defmodule Norns.Runs.Run do
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  schema "runs" do
    field :status, :string, default: "pending"
    field :trigger_type, :string
    field :input, :map, default: %{}
    field :output, :string
    field :failure_metadata, :map, default: %{}
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :depth, :integer, default: 0
    # How the run started: %{"kind" => ..., "run_id" | "trigger_id" | "hook_id"
    # | "api_key" | "source" => ...}. Empty for runs from before it was kept.
    field :origin, :map, default: %{}
    # Who the run acts for, stamped by the server from what it verified; see
    # `Norns.Runs.Caller`. Empty for runs from before it was kept.
    field :caller, :map, default: %{}
    # The agent definition version the subagent was on when the run started.
    field :definition_version, :integer

    belongs_to :account, Norns.Accounts.Account
    belongs_to :subagent, Norns.Subagents.Subagent
    # Always the subagent's agent, copied in on insert so that an agent's runs
    # are one indexed query rather than a join.
    belongs_to :agent, Norns.Agents.Agent
    belongs_to :conversation, Norns.Conversations.Conversation
    belongs_to :parent_run, Norns.Runs.Run, foreign_key: :parent_run_id
    # The run that caused this one: a launch_subagent parent, or a run whose tool
    # started it through the API. Not lineage; see `origin`.
    belongs_to :origin_run, Norns.Runs.Run, foreign_key: :origin_run_id
    belongs_to :gard, Norns.Gards.Gard
    # Set when a newer message superseded this run (status "superseded"): the
    # run that took over, or nil when the input policy started none.
    belongs_to :superseded_by_run, Norns.Runs.Run, foreign_key: :superseded_by_run_id
    # The subagent's active goal when the run started (`Norns.Goals`), if any.
    belongs_to :goal, Norns.Goals.Goal
    # A set of runs listed, capped and cancelled together (`Norns.Runs.Groups`).
    belongs_to :group, Norns.Runs.Group
    has_many :events, Norns.Runs.RunEvent

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(run, attrs) do
    run
    |> cast(attrs, [:account_id, :subagent_id, :conversation_id, :status, :trigger_type, :input, :output, :failure_metadata, :input_tokens, :output_tokens, :parent_run_id, :depth, :gard_id, :origin_run_id, :origin, :caller, :superseded_by_run_id, :goal_id, :group_id])
    |> validate_required([:account_id, :subagent_id, :status, :trigger_type])
    |> put_agent_from_subagent()
    |> put_goal_from_subagent()
    |> put_group_from_parent()
    |> validate_inclusion(:status, ["pending", "running", "waiting", "completed", "failed", "superseded"])
    |> validate_number(:depth, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:subagent_id)
    |> foreign_key_constraint(:gard_id)
    |> foreign_key_constraint(:parent_run_id)
    |> foreign_key_constraint(:origin_run_id)
    |> foreign_key_constraint(:conversation_id)
    |> foreign_key_constraint(:group_id)
    |> foreign_key_constraint(:account_id)
    # One active run per conversation (`Norns.Runs.ActiveRuns`). Inert until
    # the index exists; with it, a second active run is a changeset error
    # the caller answers as busy, not a raise.
    |> unique_constraint(:conversation_id,
      name: :runs_one_active_per_conversation,
      message: "already has an active run"
    )
  end

  defp put_agent_from_subagent(changeset) do
    with nil <- get_field(changeset, :agent_id),
         subagent_id when not is_nil(subagent_id) <- get_field(changeset, :subagent_id),
         {agent_id, version} when not is_nil(agent_id) <-
           Norns.Repo.one(from(a in Norns.Subagents.Subagent, where: a.id == ^subagent_id, select: {a.agent_id, a.definition_version})) do
      changeset
      |> put_change(:agent_id, agent_id)
      |> put_change(:definition_version, version)
    else
      _ -> changeset
    end
  end

  # A new run works on its subagent's active goal, if it has one; a child
  # launched by a run on a goal works on that goal, so the team's spend
  # counts against the goal's budget.
  defp put_goal_from_subagent(%{data: %{id: nil}} = changeset) do
    with nil <- get_field(changeset, :goal_id),
         subagent_id when is_integer(subagent_id) <- get_field(changeset, :subagent_id),
         goal_id when not is_nil(goal_id) <- Norns.Goals.active_goal_id(subagent_id) || parent_goal_id(changeset) do
      put_change(changeset, :goal_id, goal_id)
    else
      _ -> changeset
    end
  end

  defp put_goal_from_subagent(changeset), do: changeset

  # A child launched by a run in a group joins that group, so the group's
  # cap and cancel cover the whole tree under it.
  defp put_group_from_parent(%{data: %{id: nil}} = changeset) do
    with nil <- get_field(changeset, :group_id),
         parent_id when not is_nil(parent_id) <- get_field(changeset, :parent_run_id),
         group_id when not is_nil(group_id) <-
           Norns.Repo.one(from(r in __MODULE__, where: r.id == ^parent_id, select: r.group_id)) do
      put_change(changeset, :group_id, group_id)
    else
      _ -> changeset
    end
  end

  defp put_group_from_parent(changeset), do: changeset

  defp parent_goal_id(changeset) do
    case get_field(changeset, :parent_run_id) do
      nil -> nil
      parent_id -> Norns.Repo.one(from(r in __MODULE__, where: r.id == ^parent_id, select: r.goal_id))
    end
  end
end
