defmodule Norns.Agents do
  @moduledoc "Agent CRUD."

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Agents.Agent

  @doc """
  Fetch an agent by id, archived or not.

  Archived agents stay readable: their runs are still in the log, and a run
  page has to be able to name the agent that produced it.
  """
  def get_agent!(id), do: Repo.get!(Agent, id)

  @doc """
  Changeset check for anything that points at an agent (hooks, triggers):
  the agent must belong to the changeset's tenant. The foreign key alone
  only proves the agent exists — in any tenant.
  """
  def validate_agent_in_tenant(%Ecto.Changeset{} = changeset) do
    tenant_id = Ecto.Changeset.get_field(changeset, :tenant_id)
    agent_id = Ecto.Changeset.get_change(changeset, :agent_id)

    if is_nil(agent_id) or is_nil(tenant_id) or
         Repo.exists?(from a in Agent, where: a.id == ^agent_id and a.tenant_id == ^tenant_id) do
      changeset
    else
      Ecto.Changeset.add_error(changeset, :agent_id, "does not exist")
    end
  end

  @doc """
  The tenant's live agents, newest first. `realms` is a realm scope
  (`Norns.Realms`): `:all`, or the realm ids the caller may see.
  """
  def list_agents(tenant_id, realms \\ :all) do
    Agent
    |> where([a], a.tenant_id == ^tenant_id and is_nil(a.archived_at))
    |> Norns.Realms.scope_query(realms)
    |> order_by([a], desc: a.inserted_at)
    |> Repo.all()
  end

  @doc """
  A live agent by name, within `realms`. Names are unique per tenant, so a
  name in a realm outside the scope reads as not found.
  """
  def get_agent_by_name(tenant_id, name, realms \\ :all) do
    Agent
    |> where([a], a.tenant_id == ^tenant_id and a.name == ^name and is_nil(a.archived_at))
    |> Norns.Realms.scope_query(realms)
    |> Repo.one()
  end

  @doc """
  Fetch an agent of `tenant_id` that `realms` may see, archived or not.
  Anything else, another tenant's agent included, is `{:error, :not_found}`.
  """
  def fetch_agent(tenant_id, id, realms \\ :all) do
    with {:ok, id} <- cast_id(id),
         %Agent{tenant_id: ^tenant_id} = agent <- Repo.get(Agent, id),
         true <- Norns.Realms.allowed?(realms, agent.realm_id) do
      {:ok, agent}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Whether `agent_id` is an agent of `tenant_id` in `realms`."
  def agent_in_scope?(tenant_id, agent_id, realms) do
    match?({:ok, _}, fetch_agent(tenant_id, agent_id, realms))
  end

  defp cast_id(id) when is_integer(id), do: {:ok, id}

  defp cast_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp cast_id(_), do: :error

  @doc """
  Archive an agent: stamp `archived_at` and stop every process it has
  running. The row, its runs, and its conversations all stay — an event log
  you can delete is not a log. Archiving frees the name for reuse.

  Refuses while a run is in flight unless `force: true`, so cleaning up a
  stale agent can never quietly kill work someone is waiting on.
  """
  def archive(tenant_id, agent_id, opts \\ []) do
    force = Keyword.get(opts, :force, false)

    if not force and has_active_run?(agent_id) do
      {:error, :active_run}
    else
      query =
        from a in Agent,
          where: a.id == ^agent_id and a.tenant_id == ^tenant_id and is_nil(a.archived_at)

      case Repo.update_all(query, set: [archived_at: DateTime.utc_now(), status: "inactive"]) do
        {1, _} ->
          Norns.Agents.Registry.stop_all(tenant_id, agent_id)
          :ok

        {0, _} ->
          {:error, :not_found}
      end
    end
  end

  defp has_active_run?(agent_id) do
    Repo.exists?(
      from r in Norns.Runs.Run,
        where: r.agent_id == ^agent_id and r.status in ["pending", "running", "waiting"]
    )
  end

  @doc """
  Create an agent. With no `realm_id`, it goes in the tenant's default
  realm.
  """
  def create_agent(attrs) do
    %Agent{}
    |> Agent.changeset(put_default_realm(attrs))
    |> Repo.insert()
  end

  defp put_default_realm(attrs) do
    {tenant_key, realm_key} =
      if Enum.any?(Map.keys(attrs), &is_atom/1), do: {:tenant_id, :realm_id}, else: {"tenant_id", "realm_id"}

    case {Map.get(attrs, tenant_key), Map.get(attrs, realm_key)} do
      {tenant_id, nil} when not is_nil(tenant_id) ->
        Map.put(attrs, realm_key, Norns.Realms.default_realm!(tenant_id).id)

      _ ->
        attrs
    end
  end

  def update_agent(%Agent{} = agent, attrs) do
    agent
    |> Agent.changeset(attrs)
    |> Repo.update()
  end
end
