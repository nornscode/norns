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
    # The realm definition version the agent was on when the run started.
    field :definition_version, :integer

    belongs_to :tenant, Norns.Tenants.Tenant
    belongs_to :agent, Norns.Agents.Agent
    # Always the agent's realm, copied in on insert so that a realm's runs
    # are one indexed query rather than a join.
    belongs_to :realm, Norns.Realms.Realm
    belongs_to :conversation, Norns.Conversations.Conversation
    belongs_to :parent_run, Norns.Runs.Run, foreign_key: :parent_run_id
    # The run that caused this one: a launch_agent parent, or a run whose tool
    # started it through the API. Not lineage; see `origin`.
    belongs_to :origin_run, Norns.Runs.Run, foreign_key: :origin_run_id
    belongs_to :gard, Norns.Gards.Gard
    has_many :events, Norns.Runs.RunEvent

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(run, attrs) do
    run
    |> cast(attrs, [:tenant_id, :agent_id, :conversation_id, :status, :trigger_type, :input, :output, :failure_metadata, :input_tokens, :output_tokens, :parent_run_id, :depth, :gard_id, :origin_run_id, :origin])
    |> validate_required([:tenant_id, :agent_id, :status, :trigger_type])
    |> put_realm_from_agent()
    |> validate_inclusion(:status, ["pending", "running", "waiting", "completed", "failed"])
    |> validate_number(:depth, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:agent_id)
    |> foreign_key_constraint(:gard_id)
    |> foreign_key_constraint(:parent_run_id)
    |> foreign_key_constraint(:origin_run_id)
    |> foreign_key_constraint(:conversation_id)
    |> foreign_key_constraint(:tenant_id)
  end

  defp put_realm_from_agent(changeset) do
    with nil <- get_field(changeset, :realm_id),
         agent_id when not is_nil(agent_id) <- get_field(changeset, :agent_id),
         {realm_id, version} when not is_nil(realm_id) <-
           Norns.Repo.one(from(a in Norns.Agents.Agent, where: a.id == ^agent_id, select: {a.realm_id, a.definition_version})) do
      changeset
      |> put_change(:realm_id, realm_id)
      |> put_change(:definition_version, version)
    else
      _ -> changeset
    end
  end
end
