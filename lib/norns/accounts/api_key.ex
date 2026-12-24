defmodule Norns.Accounts.ApiKey do
  @moduledoc """
  A bearer token of an account, with a scope that says what it may do.

  Two kinds:

    * `api` — `%{"kind" => "api", "subagents" => "all" | [agent_id, ...]}`.
      The REST API, the subagent socket, the worker socket and (over all
      agents only) the dashboard. Over `"all"` it is what the account's
      keys in `accounts.api_keys` always were: the account's full power. Over
      a list of agents, it sees and touches only the subagents, runs,
      conversations, triggers, hooks and run webhooks of those agents, a
      worker joining on it serves only those agents, and the account-wide
      administration (keys, agents, gards, workers) answers 403.

    * `api` creator key — `%{"kind" => "api", "agents" => "created"}`.
      For a product built on Norns (an agent builder) that makes Agents for
      its users. It may create Agents, always served by the account's shared
      workers, and sees and changes only the Agents it created, like a key
      over those. On the account's open connections (no Agent of their own,
      e.g. the product's Slack app), which any Agent's definition may bind
      already, it may also add and remove its own Agents' routes.
      Account-wide administration answers 403, and it cannot join as a
      worker.

    Either api scope may add `"acts_for_people" => true`, for an app that
    signs its own users in: a run it starts may then name the person it is
    for (`caller` on send_message), and the run's caller is that person,
    `"<key name>:<their id>"`, instead of the key. Name such a key once and
    keep the name: the people's ids hang off it.

    And `"mints_creator_keys" => true`, for an app that gives each of its
    users a creator key of their own: it may make creator keys, and see,
    replace and revoke the ones it made (`/api/v2/creator_keys`).

    * `worker` — `%{"kind" => "worker", "gard_id" => id, "capabilities" =>
      [...]}`. A worker running inside a gard needs a key to join, and a
      command the subagent runs on that machine as the worker's user can read
      it from `/proc/<pid>/environ`, so whatever that key can do, the subagent
      can do. Such a key may open the worker socket, claim only that gard
      (the claim token is still required), declare capabilities no wider
      than listed, serve tasks and deliver results; every REST route answers
      403.

  Every key is listed and revocable by name. The token is shown once, on
  create, and never stored: the table keeps its SHA-256 (`token_hash`), and
  a bearer token is looked up by its hash (`hash/1`). Tokens are 192 random
  bits, so a plain hash is enough; there is nothing to guess.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(api worker)
  # What an api key may do beyond its agents, each off unless set.
  @flags ~w(acts_for_people mints_creator_keys)
  @capabilities ~w(llm tools)

  schema "api_keys" do
    field :name, :string
    # The plaintext, on a key just created only (`virtual`): never stored.
    field :token, :string, virtual: true, redact: true
    field :token_hash, :binary, redact: true
    field :scope, :map
    # The key that made this one, for a creator key an app made for one of
    # its users (`mints_creator_keys`).
    field :minted_by_key_id, :id
    # A creator key's spend caps, over every Agent it made together.
    field :hourly_cap_usd, :decimal
    field :daily_cap_usd, :decimal

    belongs_to :account, Norns.Accounts.Account

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(key, attrs) do
    key
    |> cast(attrs, [:account_id, :name, :scope])
    |> validate_required([:account_id, :name, :scope])
    |> validate_length(:name, min: 1, max: 100)
    |> validate_scope()
    |> put_token()
    |> unique_constraint([:account_id, :name], error_key: :name, message: "a key with this name already exists")
    |> unique_constraint(:token_hash)
  end

  @doc "The key's kind: `\"api\"` or `\"worker\"`."
  def kind(%__MODULE__{scope: %{"kind" => kind}}), do: kind

  @doc """
  The agent scope (`Norns.Agents`) of an api key: `:all` or a list of agent
  ids. A worker key has none: it reaches no agent's data.
  """
  def agents(%__MODULE__{scope: %{"kind" => "api", "agents" => "all"}}), do: :all
  # A creator key's Agents are the ones it made: `Norns.Accounts.agents_for/1`.
  def agents(%__MODULE__{scope: %{"kind" => "api", "agents" => "created"}}), do: []
  def agents(%__MODULE__{scope: %{"kind" => "api", "agents" => ids}}) when is_list(ids), do: ids
  def agents(_key), do: []

  @doc "Whether this is a creator key: it makes Agents and touches only those."
  def creator?(%__MODULE__{scope: %{"kind" => "api", "agents" => "created"}}), do: true
  def creator?(_key), do: false

  @doc """
  Whether this key may name the person a run is for (`acts_for_people`):
  an app that signs its own users in, sending each one's messages with a
  `caller`. See `Norns.Runs.Caller`.
  """
  def acts_for_people?(%__MODULE__{scope: %{"kind" => "api", "acts_for_people" => true}}), do: true
  def acts_for_people?(_key), do: false

  @doc """
  Whether this key may make creator keys (`mints_creator_keys`): an app
  that gives each of its users their own creator key. It sees, replaces and
  revokes only the keys it made (`minted_by_key_id`), and can't make any
  other kind.
  """
  def mints_creator_keys?(%__MODULE__{scope: %{"kind" => "api", "mints_creator_keys" => true}}), do: true
  def mints_creator_keys?(_key), do: false

  @doc "Whether this is an api key over every agent: the account's full power."
  def full?(key), do: agents(key) == :all

  @doc "The gard a worker-scoped key is bound to."
  def gard_id(%__MODULE__{scope: %{"gard_id" => gard_id}}), do: gard_id
  def gard_id(_key), do: nil

  @doc "The capabilities a worker-scoped key may declare, as atoms."
  def capabilities(%__MODULE__{scope: %{"capabilities" => caps}}) do
    Enum.map(caps, &String.to_existing_atom/1)
  end

  def capabilities(_key), do: []

  defp validate_scope(changeset) do
    case get_change(changeset, :scope) do
      nil ->
        changeset

      scope when is_map(scope) ->
        scope = Map.new(scope, fn {k, v} -> {to_string(k), v} end)

        case validate_kind(scope) do
          {:ok, scope} -> put_change(changeset, :scope, scope)
          {:error, message} -> add_error(changeset, :scope, message)
        end

      _other ->
        add_error(changeset, :scope, "must be a map")
    end
  end

  defp validate_kind(%{"kind" => "worker"} = scope) do
    scope = normalize_worker_scope(scope)

    cond do
      not is_integer(scope["gard_id"]) ->
        {:error, "gard_id is required"}

      not (is_list(scope["capabilities"]) and scope["capabilities"] != [] and
               Enum.all?(scope["capabilities"], &(&1 in @capabilities))) ->
        {:error, "capabilities must be a non-empty list from: #{Enum.join(@capabilities, ", ")}"}

      true ->
        {:ok, Map.take(scope, ["kind", "gard_id", "capabilities"])}
    end
  end

  defp validate_kind(%{"kind" => "api"} = scope) do
    agents =
      case Map.get(scope, "agents", "all") do
        created when created in ["created", :created] -> {:ok, "created"}
        other -> normalize_agents(other)
      end

    flags = Map.new(@flags, &{&1, Map.get(scope, &1, false)})

    cond do
      agents == :error ->
        {:error, "agents must be \"all\", \"created\" or a non-empty list of agent ids"}

      bad = Enum.find(@flags, &(not is_boolean(flags[&1]))) ->
        {:error, "#{bad} must be true or false"}

      not minting_valid?(scope) ->
        {:error, "max_minted_keys must be a positive whole number and minted_daily_cap_usd a positive number"}

      true ->
        {:ok, agents} = agents
        on = flags |> Enum.filter(fn {_flag, v} -> v end) |> Map.new()
        minting = if on["mints_creator_keys"], do: Map.take(scope, ["max_minted_keys", "minted_daily_cap_usd"]), else: %{}
        {:ok, %{"kind" => "api", "agents" => agents} |> Map.merge(on) |> Map.merge(minting)}
    end
  end

  defp validate_kind(_scope), do: {:error, "kind must be one of: #{Enum.join(@kinds, ", ")}"}

  defp minting_valid?(scope) do
    max = Map.get(scope, "max_minted_keys")
    cap = Map.get(scope, "minted_daily_cap_usd")
    (is_nil(max) or (is_integer(max) and max > 0)) and (is_nil(cap) or (is_number(cap) and cap > 0))
  end

  defp normalize_agents(agents) when agents in ["all", :all], do: {:ok, "all"}

  defp normalize_agents(agents) when is_list(agents) and agents != [] do
    ids = Enum.map(agents, &to_id/1)
    if Enum.all?(ids, &is_integer/1), do: {:ok, ids |> Enum.uniq() |> Enum.sort()}, else: :error
  end

  defp normalize_agents(_agents), do: :error

  defp to_id(id) when is_integer(id), do: id

  defp to_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp to_id(_id), do: nil

  # Accept atom or string keys and a gard id given as a string, the way a
  # JSON client or an Elixir caller would each naturally send them.
  defp normalize_worker_scope(scope) do
    capabilities =
      case scope["capabilities"] do
        caps when is_list(caps) -> caps |> Enum.map(&to_string/1) |> Enum.uniq()
        other -> other
      end

    gard_id = if is_integer(scope["gard_id"]) or is_binary(scope["gard_id"]), do: to_id(scope["gard_id"]), else: scope["gard_id"]

    scope
    |> Map.put("gard_id", gard_id)
    |> Map.put("capabilities", capabilities)
  end

  @doc "Set or clear a key's spend caps. A nil cap removes it."
  def caps_changeset(key, attrs) do
    key
    |> cast(attrs, [:hourly_cap_usd, :daily_cap_usd])
    |> validate_number(:hourly_cap_usd, greater_than: 0, message: "must be more than 0")
    |> validate_number(:daily_cap_usd, greater_than: 0, message: "must be more than 0")
  end

  @doc """
  What a key that mints creator keys puts on each one: at most
  `max_minted_keys` keys (default #{100}), and the daily spend cap
  `minted_daily_cap_usd` every key it makes gets and can't be raised past
  (none: the app sets each key's caps itself).
  """
  def minting_limits(%__MODULE__{scope: scope}) do
    %{max_keys: Map.get(scope, "max_minted_keys", 100), daily_cap_usd: Map.get(scope, "minted_daily_cap_usd")}
  end

  @doc "A new token for the same key: its Agents and name stay, the old token stops working."
  def rotate_changeset(%__MODULE__{} = key) do
    token = if kind(key) == "worker", do: "nrnw_" <> random(), else: "nrn_" <> random()
    key |> change(token: token, token_hash: hash(token))
  end

  @doc "What the table keeps of a token: its SHA-256."
  def hash(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  # Tokens are generated server-side, unless an operator chose one
  # (`Norns.Accounts.create_api_key/3`, `token:`). The prefix tells an
  # operator at a glance what a token in a log or an env file is: `nrnw_` a
  # worker key, `nrn_` an api key. Only the hash is stored; the token rides
  # on the returned struct, once.
  defp put_token(changeset) do
    if get_field(changeset, :token_hash) do
      changeset
    else
      token =
        case {get_field(changeset, :token), get_field(changeset, :scope)} do
          {nil, %{"kind" => "worker"}} -> "nrnw_" <> random()
          {nil, _scope} -> "nrn_" <> random()
          {token, _scope} -> token
        end

      changeset |> put_change(:token, token) |> put_change(:token_hash, hash(token))
    end
  end

  defp random, do: :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
end
