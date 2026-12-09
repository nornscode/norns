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

  @doc """
  Parse a realm scope a client gave for something that serves realms (a
  gard, a worker connection, a serverless worker): `"all"`, or a non-empty
  list of realm ids or slugs of this tenant. `{:ok, :all | ids}` or
  `{:error, message}`.
  """
  def parse_scope(_tenant_id, scope) when scope in ["all", :all], do: {:ok, :all}

  def parse_scope(tenant_id, refs) when is_list(refs) and refs != [] do
    realms = Enum.map(refs, &resolve(tenant_id, &1))

    if Enum.all?(realms, &match?(%Realm{}, &1)),
      do: {:ok, realms |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort()},
      else: {:error, "realm not found"}
  end

  def parse_scope(_tenant_id, _scope), do: {:error, "must be \"all\" or a non-empty list of realms"}

  @doc """
  Cast a client's `realms` (see `parse_scope/2`) onto a changeset's
  `realm_ids`. Left out on a new record: the tenant's default realm, where
  everything that predates realm-scoped workers lives.
  """
  def cast_realms(%Ecto.Changeset{} = changeset, attrs) do
    tenant_id = Ecto.Changeset.get_field(changeset, :tenant_id)
    ref = Map.get(attrs, "realms", Map.get(attrs, :realms, :missing))

    cond do
      is_nil(tenant_id) ->
        changeset

      ref == :missing and changeset.data.__meta__.state == :built and is_nil(changeset.data.realm_ids) ->
        Ecto.Changeset.put_change(changeset, :realm_ids, [default_realm!(tenant_id).id])

      ref == :missing ->
        changeset

      true ->
        case parse_scope(tenant_id, ref) do
          {:ok, scope} -> Ecto.Changeset.put_change(changeset, :realm_ids, to_column(scope))
          {:error, message} -> Ecto.Changeset.add_error(changeset, :realms, message)
        end
    end
  end

  @doc "Whether every realm `inner` covers is also covered by `outer`."
  def subset?(_inner, :all), do: true
  def subset?(:all, _outer), do: false
  def subset?(inner, outer) when is_list(inner) and is_list(outer), do: Enum.all?(inner, &(&1 in outer))

  @doc """
  A realm scope as stored in a `realm_ids` column (gards, serverless
  workers): NULL means every realm.
  """
  def to_column(:all), do: nil
  def to_column(ids) when is_list(ids), do: ids

  def from_column(nil), do: :all
  def from_column(ids) when is_list(ids), do: ids

  defp cast_id(id) when is_integer(id), do: {:ok, id}

  defp cast_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp cast_id(_), do: :error
end
