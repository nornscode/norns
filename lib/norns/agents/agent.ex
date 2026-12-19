defmodule Norns.Agents.Agent do
  @moduledoc """
  An isolation level between an account and its subagents.

  Subagents and their runs live in exactly one agent. A subagent sees, launches
  and inspects only the subagents and runs of its own agent; an API key may be
  limited to some agents; a run webhook may hear one agent or all of them.
  Every account has a `default` agent, which is where anything that never
  names an agent lands.

  Agents say *who sees what*. Gards say *where tools run*. The two are
  independent: workers and gards are account-wide infrastructure, and an
  subagent in any agent can dispatch into any gard of the account.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "agents" do
    field :name, :string
    field :slug, :string
    field :archived_at, :utc_datetime_usec

    # Paused: nothing new starts (see `Norns.Agents.Control`). The reason is
    # "manual" or "budget_exceeded"; `paused_until` is when a spend-cap
    # pause lifts on its own.
    field :paused_at, :utc_datetime_usec
    field :paused_reason, :string
    field :paused_until, :utc_datetime_usec

    # Spend ceilings in US dollars per UTC hour and UTC day. nil: no cap.
    field :hourly_cap_usd, :decimal
    field :daily_cap_usd, :decimal

    # Who may serve its runs (`Norns.Workers.WorkerRegistry`). "own": only
    # workers that name it (its own key, a gard, `agents: [...]`) or serve
    # every Agent by choice (`agents: "all"`). "shared": also the account's
    # shared workers (`agents: "shared"`), so an Agent built in the
    # platform runs without a worker of its own.
    field :workers, :string, default: "own"

    # Where its definition is edited (`Norns.Agents.Definition.push/4`).
    # "code": an app pushes it, usually at boot. "norns": it is edited in
    # Norns (MCP, dashboard), and a push from code is skipped so an app
    # restart can't undo the edit.
    field :definition_owner, :string, default: "code"

    # Its own model keys (`Norns.Agents.ModelKeys`): provider => the name of
    # a credential holding the key. LLM tasks for that provider's models carry
    # a stand-in for it, so shared workers bill the Agent's key, not the
    # operator's. Set through `ModelKeys.put/2`, never cast.
    field :model_keys, :map, default: %{}

    # The creator key that made it (`Norns.Accounts.ApiKey`, scope
    # `agents: "created"`), or nil. That key sees and changes it; set once,
    # at create, never cast.
    field :created_by_key_id, :id

    belongs_to :account, Norns.Accounts.Account

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(agent, attrs) do
    agent
    |> cast(attrs, [:account_id, :name, :slug, :workers, :definition_owner])
    |> put_slug()
    |> validate_required([:account_id, :name, :slug, :workers, :definition_owner])
    |> validate_inclusion(:workers, worker_modes(), message: "must be \"own\" or \"shared\"")
    |> validate_inclusion(:definition_owner, definition_owners(), message: "must be \"code\" or \"norns\"")
    |> validate_length(:name, min: 1, max: 100)
    |> validate_format(:slug, ~r/^[a-z0-9][a-z0-9-]{0,62}$/,
      message: "lowercase letters, digits and dashes, 63 at most"
    )
    |> unique_constraint(:slug, name: :agents_account_id_slug_index, message: "an agent with this slug already exists")
    |> foreign_key_constraint(:account_id)
  end

  @doc "The values `workers` takes."
  def worker_modes, do: ["own", "shared"]

  @doc "The values `definition_owner` takes."
  def definition_owners, do: ["code", "norns"]

  @doc "Set or clear the spend caps. A blank or nil cap removes it."
  def caps_changeset(agent, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), if(v == "", do: nil, else: v)} end)

    agent
    |> cast(attrs, [:hourly_cap_usd, :daily_cap_usd])
    |> validate_number(:hourly_cap_usd, greater_than: 0, message: "must be more than 0")
    |> validate_number(:daily_cap_usd, greater_than: 0, message: "must be more than 0")
  end

  # A slug left out is made from the name: "GoodHype Prod" -> "goodhype-prod".
  defp put_slug(changeset) do
    case {get_field(changeset, :slug), get_field(changeset, :name)} do
      {slug, name} when slug in [nil, ""] and is_binary(name) ->
        slug =
          name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "-")
          |> String.trim("-")
          |> String.slice(0, 63)

        put_change(changeset, :slug, slug)

      _ ->
        changeset
    end
  end
end
