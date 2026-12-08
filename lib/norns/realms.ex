defmodule Norns.Realms do
  @moduledoc """
  Realms: the isolation level between a tenant and its agents
  (`Norns.Realms.Realm`).

  A *realm scope* is what a caller may see: `:all`, or a list of realm ids.
  A tenant key and an all-realm API key carry `:all`; a key minted for some
  realms carries their ids.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Realms.Realm

  @type scope :: :all | [integer()]

  @default_slug "default"

  def default_slug, do: @default_slug

  def list_realms(tenant_id) do
    Repo.all(from r in Realm, where: r.tenant_id == ^tenant_id, order_by: [asc: r.id])
  end

  @doc "The realms of `tenant_id` that `scope` may see."
  def list_realms(tenant_id, :all), do: list_realms(tenant_id)

  def list_realms(tenant_id, ids) when is_list(ids) do
    Repo.all(from r in Realm, where: r.tenant_id == ^tenant_id and r.id in ^ids, order_by: [asc: r.id])
  end

  def get_realm(tenant_id, id) do
    case cast_id(id) do
      {:ok, id} -> Repo.get_by(Realm, id: id, tenant_id: tenant_id)
      :error -> nil
    end
  end

  def get_realm_by_slug(tenant_id, slug) when is_binary(slug) do
    Repo.get_by(Realm, tenant_id: tenant_id, slug: slug)
  end

  @doc "Find a realm by id (integer or numeric string) or slug."
  def resolve(tenant_id, ref) when is_integer(ref), do: get_realm(tenant_id, ref)

  def resolve(tenant_id, ref) when is_binary(ref) do
    case Integer.parse(ref) do
      {_id, ""} -> get_realm(tenant_id, ref)
      _ -> get_realm_by_slug(tenant_id, ref)
    end
  end

  def resolve(_tenant_id, _ref), do: nil

  def create_realm(tenant_id, attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("tenant_id", tenant_id)

    %Realm{}
    |> Realm.changeset(attrs)
    |> Repo.insert()
  end

  @doc "The tenant's `default` realm, created on first use."
  def default_realm!(tenant_id) do
    case get_realm_by_slug(tenant_id, @default_slug) do
      %Realm{} = realm ->
        realm

      nil ->
        %Realm{}
        |> Realm.changeset(%{tenant_id: tenant_id, name: "Default", slug: @default_slug})
        |> Repo.insert(on_conflict: :nothing, conflict_target: [:tenant_id, :slug])

        get_realm_by_slug(tenant_id, @default_slug)
    end
  end

  @doc """
  Delete an empty realm. The default realm stays, and so does any realm
  that still holds an agent, archived or not: its runs are the log.
  """
  def delete_realm(tenant_id, ref) do
    case resolve(tenant_id, ref) do
      nil ->
        {:error, :not_found}

      %Realm{slug: @default_slug} ->
        {:error, :default_realm}

      realm ->
        if Repo.exists?(from a in Norns.Agents.Agent, where: a.realm_id == ^realm.id) do
          {:error, :not_empty}
        else
          Repo.delete(realm)
        end
    end
  end

  @doc "Live (unarchived) agent count per realm id."
  def agent_counts(tenant_id) do
    from(a in Norns.Agents.Agent,
      where: a.tenant_id == ^tenant_id and is_nil(a.archived_at),
      group_by: a.realm_id,
      select: {a.realm_id, count(a.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Whether `scope` may see `realm_id`."
  def allowed?(:all, _realm_id), do: true
  def allowed?(ids, realm_id) when is_list(ids), do: realm_id in ids

  @doc "Narrow a query on a schema with a `realm_id` field to `scope`."
  def scope_query(query, :all), do: query
  def scope_query(query, ids) when is_list(ids), do: where(query, [x], x.realm_id in ^ids)

  @doc """
  Narrow a query on a schema with an `agent_id` (triggers, hooks,
  conversations) to the agents of `scope`.
  """
  def scope_by_agent(query, :all), do: query

  def scope_by_agent(query, ids) when is_list(ids) do
    agents = from(a in Norns.Agents.Agent, where: a.realm_id in ^ids, select: a.id)
    where(query, [x], x.agent_id in subquery(agents))
  end

  defp cast_id(id) when is_integer(id), do: {:ok, id}

  defp cast_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp cast_id(_), do: :error
end
