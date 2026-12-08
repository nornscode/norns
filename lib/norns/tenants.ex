defmodule Norns.Tenants do
  @moduledoc "Tenant CRUD and API keys."


  import Ecto.Query

  alias Norns.Repo
  alias Norns.Tenants.{ApiKey, Tenant}

  def get_tenant!(id), do: Repo.get!(Tenant, id)

  def get_tenant_by_slug(slug), do: Repo.get_by(Tenant, slug: slug)

  def list_tenants, do: Repo.all(Tenant)

  @doc """
  Resolve a full-power token to its tenant: a value of the tenant's legacy
  `api_keys` map, or an `api` key over all realms.

  Every caller of this function (the dashboard session, the
  `NornsWeb.Plugs.Auth`-less paths) needs the tenant's full power, so a
  worker key or a key limited to some realms does not resolve here.
  `authenticate/1` is the lookup that accepts every key.
  """
  def get_tenant_by_api_key(token) when is_binary(token) do
    case authenticate(token) do
      {:ok, tenant, nil} -> {:ok, tenant}
      {:ok, tenant, %ApiKey{} = key} -> if ApiKey.full?(key), do: {:ok, tenant}, else: :error
      :error -> :error
    end
  end

  def get_tenant_by_api_key(_token), do: :error

  @doc """
  Resolve a bearer token to its tenant and its key.

  `{:ok, tenant, nil}` is a legacy key from the tenant's `api_keys` map,
  with the tenant's full power; `{:ok, tenant, %ApiKey{}}` is a key from the
  table, whose scope the caller reads (`ApiKey.kind/1`, `ApiKey.realms/1`).
  """
  def authenticate(token) when is_binary(token) do
    case Enum.find(list_tenants(), fn t -> token in Map.values(t.api_keys || %{}) end) do
      %Tenant{} = tenant ->
        {:ok, tenant, nil}

      nil ->
        case Repo.one(from k in ApiKey, where: k.token == ^token, preload: :tenant) do
          %ApiKey{tenant: tenant} = key -> {:ok, tenant, key}
          nil -> :error
        end
    end
  end

  def authenticate(_token), do: :error

  @doc "The realm scope of an authenticated key: `nil` (a legacy tenant key) is `:all`."
  def realms_for(nil), do: :all
  def realms_for(%ApiKey{} = key), do: ApiKey.realms(key)

  @doc "Create a tenant, with its default realm."
  def create_tenant(attrs) do
    with {:ok, tenant} <- %Tenant{} |> Tenant.changeset(attrs) |> Repo.insert() do
      Norns.Realms.default_realm!(tenant.id)
      {:ok, tenant}
    end
  end

  @doc "Generate a random API key."
  def generate_api_key do
    "nrn_" <> (:crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false))
  end

  @doc "Find or create the default tenant."
  def ensure_default_tenant do
    case get_tenant_by_slug("default") do
      %Tenant{} = t ->
        {:ok, t}

      nil ->
        create_tenant(%{name: "Default", slug: "default", api_keys: %{}})
    end
  end

  # -- Keys --

  @doc """
  Issue a key. The token is on the returned struct and nowhere else
  afterwards; list and show never include it.

  A worker scope must name a gard of this tenant that is not destroyed: a
  key for a gard that cannot be claimed could never be used. An api scope
  over named realms must name realms of this tenant.

  `opts[:token]` sets the token instead of generating one: for a key whose
  value an operator already chose (`NORNS_DEFAULT_TENANT_KEY`, setup).
  """
  def create_api_key(tenant_id, attrs, opts \\ []) do
    attrs =
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("tenant_id", tenant_id)
      |> Map.update("scope", nil, &resolve_realm_slugs(tenant_id, &1))

    key =
      case Keyword.get(opts, :token) do
        nil -> %ApiKey{}
        token -> %ApiKey{token: token}
      end

    changeset = ApiKey.changeset(key, attrs)

    with %{valid?: true} <- changeset,
         :ok <- check_scope_target(tenant_id, Ecto.Changeset.get_change(changeset, :scope)) do
      Repo.insert(changeset)
    else
      %Ecto.Changeset{} = invalid -> {:error, invalid}
      {:error, message} -> {:error, Ecto.Changeset.add_error(changeset, :scope, message)}
    end
  end

  # An api scope may name realms by slug as well as id.
  defp resolve_realm_slugs(tenant_id, %{} = scope) do
    scope = Map.new(scope, fn {k, v} -> {to_string(k), v} end)

    case scope do
      %{"kind" => "api", "realms" => refs} when is_list(refs) ->
        Map.put(scope, "realms", Enum.map(refs, &realm_ref_to_id(tenant_id, &1)))

      _ ->
        scope
    end
  end

  defp resolve_realm_slugs(_tenant_id, scope), do: scope

  defp realm_ref_to_id(tenant_id, ref) when is_binary(ref) do
    case Integer.parse(ref) do
      {_id, ""} -> ref
      _ -> with %{id: id} <- Norns.Realms.get_realm_by_slug(tenant_id, ref), do: id
    end
  end

  defp realm_ref_to_id(_tenant_id, ref), do: ref

  @doc "Issue an api key over every realm: the tenant's full power."
  def create_admin_key(tenant_id, name, opts \\ []) do
    create_api_key(tenant_id, %{name: name, scope: %{"kind" => "api", "realms" => "all"}}, opts)
  end

  defp check_scope_target(tenant_id, %{"kind" => "worker", "gard_id" => gard_id}) do
    case Norns.Gards.get_gard(tenant_id, gard_id) do
      nil -> {:error, "gard not found"}
      %{status: "destroyed"} -> {:error, "gard is destroyed"}
      _gard -> :ok
    end
  end

  defp check_scope_target(tenant_id, %{"kind" => "api", "realms" => ids}) when is_list(ids) do
    found = tenant_id |> Norns.Realms.list_realms(ids) |> length()
    if found == length(ids), do: :ok, else: {:error, "realm not found"}
  end

  defp check_scope_target(_tenant_id, _scope), do: :ok

  def list_api_keys(tenant_id) do
    Repo.all(from k in ApiKey, where: k.tenant_id == ^tenant_id, order_by: k.id)
  end

  def get_api_key(tenant_id, name) when is_binary(name) do
    Repo.get_by(ApiKey, tenant_id: tenant_id, name: name)
  end

  @doc "Whether a key is still issued. A revoked key's open connections check this before doing anything further."
  def api_key_live?(%ApiKey{id: id}), do: Repo.exists?(from k in ApiKey, where: k.id == ^id)

  @doc """
  Revoke a key by name. The next request on it is a 401. A worker connected
  on a worker key is told and its channel closes (`NornsWeb.WorkerChannel`), which fails its in-flight
  tasks through the ordinary disconnect path.
  """
  def revoke_api_key(tenant_id, name) do
    case get_api_key(tenant_id, name) do
      nil ->
        {:error, :not_found}

      key ->
        {:ok, _} = Repo.delete(key)
        broadcast_revoked(key)
        :ok
    end
  end

  @doc "Revoke every key scoped to a gard. Part of destroying the gard: a key for a gard that no longer exists is a key for nothing."
  def revoke_gard_keys(tenant_id, gard_id) do
    keys =
      Repo.all(
        from k in ApiKey,
          where: k.tenant_id == ^tenant_id and fragment("(?->>'gard_id')::bigint = ?", k.scope, ^gard_id)
      )

    Enum.each(keys, fn key ->
      Repo.delete(key)
      broadcast_revoked(key)
    end)

    :ok
  end

  @doc "The PubSub topic a connection authenticated with `key` listens on for its revocation."
  def api_key_topic(%ApiKey{id: id}), do: "api_key:#{id}"

  defp broadcast_revoked(key) do
    Phoenix.PubSub.broadcast(Norns.PubSub, api_key_topic(key), {:api_key_revoked, key.id})
  end
end
