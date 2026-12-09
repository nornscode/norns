defmodule Norns.Tenants.ApiKey do
  @moduledoc """
  A bearer token of a tenant, with a scope that says what it may do.

  Two kinds:

    * `api` — `%{"kind" => "api", "realms" => "all" | [realm_id, ...]}`.
      The REST API, the agent socket, the worker socket and (over all
      realms only) the dashboard. Over `"all"` it is what the tenant's
      keys in `tenants.api_keys` always were: the tenant's full power. Over
      a list of realms, it sees and touches only the agents, runs,
      conversations, triggers, hooks and run webhooks of those realms, a
      worker joining on it serves only those realms, and the tenant-wide
      administration (keys, realms, gards, workers) answers 403.

    * `worker` — `%{"kind" => "worker", "gard_id" => id, "capabilities" =>
      [...]}`. A worker running inside a gard needs a key to join, and a
      command the agent runs on that machine as the worker's user can read
      it from `/proc/<pid>/environ`, so whatever that key can do, the agent
      can do. Such a key may open the worker socket, claim only that gard
      (the claim token is still required), declare capabilities no wider
      than listed, serve tasks and deliver results; every REST route answers
      403.

  Every key is listed and revocable by name. The token is shown once, on
  create.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(api worker)
  @capabilities ~w(llm tools)

  schema "api_keys" do
    field :name, :string
    field :token, :string
    field :scope, :map

    belongs_to :tenant, Norns.Tenants.Tenant

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(key, attrs) do
    key
    |> cast(attrs, [:tenant_id, :name, :scope])
    |> validate_required([:tenant_id, :name, :scope])
    |> validate_length(:name, min: 1, max: 100)
    |> validate_scope()
    |> put_token()
    |> unique_constraint([:tenant_id, :name], message: "a key with this name already exists")
    |> unique_constraint(:token)
  end

  @doc "The key's kind: `\"api\"` or `\"worker\"`."
  def kind(%__MODULE__{scope: %{"kind" => kind}}), do: kind

  @doc """
  The realm scope (`Norns.Realms`) of an api key: `:all` or a list of realm
  ids. A worker key has none: it reaches no realm's data.
  """
  def realms(%__MODULE__{scope: %{"kind" => "api", "realms" => "all"}}), do: :all
  def realms(%__MODULE__{scope: %{"kind" => "api", "realms" => ids}}) when is_list(ids), do: ids
  def realms(_key), do: []

  @doc "Whether this is an api key over every realm: the tenant's full power."
  def full?(key), do: realms(key) == :all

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
    case normalize_realms(Map.get(scope, "realms", "all")) do
      {:ok, realms} -> {:ok, %{"kind" => "api", "realms" => realms}}
      :error -> {:error, "realms must be \"all\" or a non-empty list of realm ids"}
    end
  end

  defp validate_kind(_scope), do: {:error, "kind must be one of: #{Enum.join(@kinds, ", ")}"}

  defp normalize_realms(realms) when realms in ["all", :all], do: {:ok, "all"}

  defp normalize_realms(realms) when is_list(realms) and realms != [] do
    ids = Enum.map(realms, &to_id/1)
    if Enum.all?(ids, &is_integer/1), do: {:ok, ids |> Enum.uniq() |> Enum.sort()}, else: :error
  end

  defp normalize_realms(_realms), do: :error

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

  # Tokens are generated server-side, never supplied. The prefix tells an
  # operator at a glance what a token in a log or an env file is: `nrnw_` a
  # worker key, `nrn_` an api key.
  defp put_token(changeset) do
    case {get_field(changeset, :token), get_field(changeset, :scope)} do
      {nil, %{"kind" => "worker"}} -> put_change(changeset, :token, "nrnw_" <> random())
      {nil, _scope} -> put_change(changeset, :token, "nrn_" <> random())
      _ -> changeset
    end
  end

  defp random, do: :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
end
