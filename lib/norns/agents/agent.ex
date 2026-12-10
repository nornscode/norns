defmodule Norns.Agents.Agent do
  use Ecto.Schema
  import Ecto.Changeset

  schema "agents" do
    field :name, :string
    field :purpose, :string
    field :status, :string, default: "inactive"
    field :system_prompt, :string
    field :model, :string, default: "claude-sonnet-5"
    field :model_config, :map, default: %{}
    field :tools_config, :map, default: %{}
    field :max_steps, :integer, default: 50
    # Pins the agent's role in its constellation. nil: derived from the realm's
    # agent graph, see Norns.Agents.Graph.
    field :role, :string
    # Agents that are copies of one shape (one per Signal group) share a
    # family and are drawn as one node.
    field :family, :string
    # The realm definition version that last declared this agent; nil for an
    # agent made one at a time. See Norns.Realms.Definition.
    field :definition_version, :integer
    # Set when the agent is retired. The row stays: its runs are the log.
    field :archived_at, :utc_datetime_usec

    belongs_to :tenant, Norns.Tenants.Tenant
    belongs_to :realm, Norns.Realms.Realm
    has_many :runs, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(agent, attrs) do
    agent
    |> cast(attrs, [:name, :purpose, :status, :system_prompt, :model, :model_config, :tools_config, :max_steps, :role, :family, :definition_version, :tenant_id, :realm_id, :archived_at])
    |> validate_required([:name, :status, :system_prompt, :tenant_id, :realm_id])
    |> validate_inclusion(:status, ["inactive", "idle", "running"])
    |> validate_inclusion(:role, ["entry_point", "subagent"], message: "must be entry_point, subagent or null")
    |> unique_constraint([:tenant_id, :name])
    |> foreign_key_constraint(:tenant_id)
    |> foreign_key_constraint(:realm_id)
    |> validate_realm_in_tenant()
  end

  # The foreign key only proves the realm exists, in any tenant.
  defp validate_realm_in_tenant(changeset) do
    tenant_id = get_field(changeset, :tenant_id)
    realm_id = get_change(changeset, :realm_id)

    if is_nil(realm_id) or is_nil(tenant_id) or Norns.Realms.get_realm(tenant_id, realm_id) do
      changeset
    else
      add_error(changeset, :realm_id, "does not exist")
    end
  end
end
