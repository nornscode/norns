defmodule Norns.Gards.Gard do
  @moduledoc """
  A gard is a bounded execution context — a filesystem, a container, a VM —
  where exactly one worker operates. Norns tracks gards and routes tool
  dispatch to them; it never creates or manages the underlying
  infrastructure (that's the provisioner's job — see `docs/gards.md`).

  Statuses: `pending` (created, no worker yet) → `ready` (worker claimed) →
  `disconnected` (worker gone, reconnect allowed) → `destroyed` (terminal;
  soft-delete only, the row stays for referential integrity with runs).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(pending ready disconnected destroyed)

  schema "gards" do
    field :name, :string
    field :status, :string, default: "pending"
    field :template, :string
    # Shown once, on create; only its hash is stored.
    field :claim_token, :string, virtual: true, redact: true
    field :claim_token_hash, :binary, redact: true
    field :metadata, :map, default: %{}
    # The agents whose runs may use this gard; NULL is every agent. Set at
    # create (`agents`: "all" or ids/slugs; default: the default agent) and
    # fixed after, since its worker's agents are read when it joins.
    field :agent_ids, {:array, :integer}

    belongs_to :account, Norns.Accounts.Account
    has_many :ports, Norns.Gards.GardPort

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  def changeset(gard, attrs) do
    gard
    |> cast(attrs, [:account_id, :name, :template, :metadata])
    |> validate_required([:account_id])
    |> Norns.Agents.cast_agents(attrs)
    |> put_claim_token()
  end

  @doc "The gard's agent scope: `:all` or agent ids."
  def agents(%__MODULE__{agent_ids: ids}), do: Norns.Agents.from_column(ids)

  @doc "Whether a run in `agent_id` may use this gard."
  def serves_agent?(%__MODULE__{} = gard, agent_id), do: Norns.Agents.allowed?(agents(gard), agent_id)

  def update_changeset(gard, attrs) do
    cast(gard, attrs, [:name, :template, :metadata])
  end

  @doc "What `claim_token_hash` holds for a token."
  def hash(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  # Claim tokens are always generated server-side — never user-supplied.
  defp put_claim_token(changeset) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    change(changeset, claim_token: token, claim_token_hash: hash(token))
  end
end
