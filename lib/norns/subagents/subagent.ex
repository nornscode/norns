defmodule Norns.Subagents.Subagent do
  use Ecto.Schema
  import Ecto.Changeset

  schema "subagents" do
    field :name, :string
    field :purpose, :string
    field :system_prompt, :string
    field :model, :string, default: "claude-sonnet-5"
    field :model_config, :map, default: %{}
    field :tools_config, :map, default: %{}
    field :max_steps, :integer, default: 50
    # Pins the subagent's role in its constellation. nil: derived from the agent's
    # subagent graph, see Norns.Subagents.Graph.
    field :role, :string
    # Subagents that are copies of one shape (one per Signal group) share a
    # family and are drawn as one node.
    field :family, :string
    # The agent definition version that last declared this subagent; nil for an
    # subagent made one at a time. See Norns.Agents.Definition.
    field :definition_version, :integer
    # Set when the subagent is retired. The row stays: its runs are the log.
    field :archived_at, :utc_datetime_usec

    belongs_to :account, Norns.Accounts.Account
    belongs_to :agent, Norns.Agents.Agent
    has_many :runs, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(subagent, attrs) do
    subagent
    |> cast(attrs, [:name, :purpose, :system_prompt, :model, :model_config, :tools_config, :max_steps, :role, :family, :definition_version, :account_id, :agent_id, :archived_at])
    |> validate_required([:name, :system_prompt, :account_id, :agent_id])
    |> validate_inclusion(:role, ["entry_point", "subagent"], message: "must be entry_point, subagent or null")
    |> validate_input_policy()
    |> unique_constraint([:account_id, :name])
    |> foreign_key_constraint(:account_id)
    |> foreign_key_constraint(:agent_id)
    |> validate_agent_in_account()
  end

  # `input_policy` and `debounce_ms` ride in model_config beside the other
  # runtime knobs; a typo there would silently mean `queue`, so refuse it.
  defp validate_input_policy(changeset) do
    config = get_field(changeset, :model_config) || %{}
    alias Norns.Subagents.SubagentDef

    changeset =
      case Map.fetch(config, "input_policy") do
        {:ok, value} when not is_nil(value) ->
          if SubagentDef.input_policy(value),
            do: changeset,
            else: add_error(changeset, :model_config, "input_policy must be one of: #{Enum.join(SubagentDef.input_policies(), ", ")}")

        _ ->
          changeset
      end

    case Map.fetch(config, "debounce_ms") do
      {:ok, ms} when is_integer(ms) and ms >= 0 ->
        if ms <= SubagentDef.max_debounce_ms(),
          do: changeset,
          else: add_error(changeset, :model_config, "debounce_ms must be at most #{SubagentDef.max_debounce_ms()}")

      {:ok, nil} ->
        changeset

      {:ok, _} ->
        add_error(changeset, :model_config, "debounce_ms must be a non-negative integer")

      :error ->
        changeset
    end
  end

  # The foreign key only proves the agent exists, in any account.
  defp validate_agent_in_account(changeset) do
    account_id = get_field(changeset, :account_id)
    agent_id = get_change(changeset, :agent_id)

    if is_nil(agent_id) or is_nil(account_id) or Norns.Agents.get_agent(account_id, agent_id) do
      changeset
    else
      add_error(changeset, :agent_id, "does not exist")
    end
  end
end
