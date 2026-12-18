defmodule Norns.Agents do
  @moduledoc """
  Agents: the isolation level between an account and its subagents
  (`Norns.Agents.Agent`).

  A *agent scope* is what a caller may see: `:all`, or a list of agent ids.
  An account key and an all-agent API key carry `:all`; a key minted for some
  agents carries their ids.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Agents.Agent

  @type scope :: :all | [integer()]

  @default_slug "default"

  def default_slug, do: @default_slug

  @doc "The account's live (unarchived) agents."
  def list_agents(account_id) do
    Repo.all(from r in Agent, where: r.account_id == ^account_id and is_nil(r.archived_at), order_by: [asc: r.id])
  end

  @doc "The live agents of `account_id` that `scope` may see."
  def list_agents(account_id, :all), do: list_agents(account_id)

  def list_agents(account_id, ids) when is_list(ids) do
    Repo.all(
      from r in Agent,
        where: r.account_id == ^account_id and r.id in ^ids and is_nil(r.archived_at),
        order_by: [asc: r.id]
    )
  end

  @doc "Every agent of the account, archived ones too: for naming ids in old records."
  def list_all_agents(account_id) do
    Repo.all(from r in Agent, where: r.account_id == ^account_id, order_by: [asc: r.id])
  end

  def get_agent(account_id, id) do
    case cast_id(id) do
      {:ok, id} -> Repo.get_by(Agent, id: id, account_id: account_id)
      :error -> nil
    end
  end

  def get_agent_by_slug(account_id, slug) when is_binary(slug) do
    Repo.get_by(Agent, account_id: account_id, slug: slug)
  end

  @doc "Find an agent by id (integer or numeric string) or slug."
  def resolve(account_id, ref) when is_integer(ref), do: get_agent(account_id, ref)

  def resolve(account_id, ref) when is_binary(ref) do
    case Integer.parse(ref) do
      {_id, ""} -> get_agent(account_id, ref)
      _ -> get_agent_by_slug(account_id, ref)
    end
  end

  def resolve(_account_id, _ref), do: nil

  @doc """
  Create an Agent. The operator's limits (`Norns.Limits.check_new_agent/1`)
  may refuse it: the changeset then carries the reason on `:agents`.
  """
  def create_agent(account_id, attrs, opts \\ []) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("account_id", account_id)

    changeset =
      %Agent{}
      |> Agent.changeset(attrs)
      |> Ecto.Changeset.put_change(:created_by_key_id, Keyword.get(opts, :created_by_key_id))

    with :ok <- check_limit(account_id, changeset) do
      changeset
      |> Repo.insert()
      |> tap(&workers_changed/1)
    end
  end

  defp check_limit(account_id, changeset) do
    case Norns.Limits.check_new_agent(account_id) do
      :ok -> :ok
      {:error, message} -> {:error, Ecto.Changeset.add_error(%{changeset | action: :insert}, :agents, message)}
    end
  end

  @doc """
  The ids of the Agents a creator key made, archived ones included so the
  key can restore them. This is that key's agent scope.
  """
  def created_by(key_id) do
    Repo.all(from a in Agent, where: a.created_by_key_id == ^key_id, select: a.id, order_by: a.id)
  end

  @doc "The account's `default` agent, created on first use."
  def default_agent!(account_id) do
    case get_agent_by_slug(account_id, @default_slug) do
      %Agent{} = agent ->
        agent

      nil ->
        %Agent{}
        |> Agent.changeset(%{account_id: account_id, name: "Default", slug: @default_slug})
        |> Repo.insert(on_conflict: :nothing, conflict_target: [:account_id, :slug])

        get_agent_by_slug(account_id, @default_slug)
    end
  end

  @doc """
  Rename an agent: its `name`, `slug`, or both. Everything else refers to
  it by id, so a new slug only changes its URL and what definition pushes
  name. The default agent keeps its slug.
  """
  def update_agent(account_id, ref, attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.take(["name", "slug", "workers", "definition_owner"])

    case resolve(account_id, ref) do
      nil ->
        {:error, :not_found}

      agent ->
        if agent.slug == @default_slug and Map.get(attrs, "slug", @default_slug) != @default_slug do
          {:error, :default_agent}
        else
          agent |> Agent.changeset(attrs) |> Repo.update() |> tap(&workers_changed/1)
        end
    end
  end

  @doc """
  Delete an agent. One that never held a subagent is deleted outright;
  one that did is archived instead (`archive_agent/3`), because its runs
  are the log. The default agent stays.

  Returns `{:ok, :deleted}`, `{:ok, :archived}` or `{:error, reason}`.
  """
  def delete_agent(account_id, ref, opts \\ []) do
    case resolve(account_id, ref) do
      nil ->
        {:error, :not_found}

      %Agent{slug: @default_slug} ->
        {:error, :default_agent}

      agent ->
        if Repo.exists?(from a in Norns.Subagents.Subagent, where: a.agent_id == ^agent.id) do
          with :ok <- archive_agent(account_id, agent, opts), do: {:ok, :archived}
        else
          with {:ok, _} <- Repo.delete(agent), do: {:ok, :deleted}
        end
    end
  end

  @doc """
  Archive an agent and every live subagent in it. It drops out of lists
  and counts; its runs, costs and definition versions stay. Refused with
  `{:error, :active_run}` while one of its subagents has a run under way,
  unless `force: true`. Pushing a definition to it brings it back.
  """
  def archive_agent(account_id, agent_or_ref, opts \\ [])

  def archive_agent(_account_id, %Agent{slug: @default_slug}, _opts),
    do: {:error, :default_agent}

  def archive_agent(account_id, %Agent{} = agent, opts) do
    force = Keyword.get(opts, :force, false)

    subagent_ids =
      Repo.all(
        from a in Norns.Subagents.Subagent,
          where: a.account_id == ^account_id and a.agent_id == ^agent.id and is_nil(a.archived_at),
          select: a.id
      )

    active? =
      Repo.exists?(
        from r in Norns.Runs.Run,
          where: r.subagent_id in ^subagent_ids and r.status in ["pending", "running", "waiting"]
      )

    if active? and not force do
      {:error, :active_run}
    else
      # The agent is stamped first, so every subagent archived with it is
      # stamped at or after it: that is how restore_agent/2 finds them.
      from(r in Agent, where: r.id == ^agent.id and r.account_id == ^account_id)
      |> Repo.update_all(set: [archived_at: DateTime.utc_now()])

      Enum.each(subagent_ids, &Norns.Subagents.archive(account_id, &1, force: true))
      workers_changed({:ok, agent})

      :ok
    end
  end

  def archive_agent(account_id, ref, opts) do
    case resolve(account_id, ref) do
      nil -> {:error, :not_found}
      agent -> archive_agent(account_id, agent, opts)
    end
  end

  @doc "Bring an archived agent back, on its own (a definition push revives the subagents it declares)."
  def unarchive_agent(%Agent{archived_at: nil} = agent), do: {:ok, agent}

  def unarchive_agent(%Agent{} = agent) do
    changeset = Ecto.Changeset.change(agent, archived_at: nil)

    with :ok <- check_limit(agent.account_id, changeset) do
      changeset |> Repo.update() |> tap(&workers_changed/1)
    end
  end

  @doc """
  Restore an archived agent and the subagents that were archived with it
  (those archived since the agent was). A subagent whose name a live one
  has taken since stays archived; its name is in `skipped`.

  Returns `{:ok, %{agent: agent, restored: names, skipped: names}}`.
  """
  def restore_agent(account_id, ref) do
    case resolve(account_id, ref) do
      nil ->
        {:error, :not_found}

      %Agent{archived_at: nil} = agent ->
        {:ok, %{agent: agent, restored: [], skipped: []}}

      %Agent{archived_at: at} = agent ->
        with {:ok, agent} <- unarchive_agent(agent) do
          restore_archived_with(account_id, agent, at)
        end
    end
  end

  defp restore_archived_with(account_id, agent, at) do
    {restored, skipped} =
      Norns.Subagents.list_archived(account_id, agent.id)
      |> Enum.filter(&(DateTime.compare(&1.archived_at, at) != :lt))
      |> Enum.split_with(&match?({:ok, _}, Norns.Subagents.restore(account_id, &1.id)))

    {:ok, %{agent: agent, restored: Enum.map(restored, & &1.name), skipped: Enum.map(skipped, & &1.name)}}
  end

  @doc """
  Whether Agent `agent_id` lets shared workers serve it (`workers:
  "shared"`). Its subagents then get only the worker tools they name
  (`Norns.Subagents.ToolPolicy`). False for nil.
  """
  def shared_workers?(nil), do: false

  def shared_workers?(agent_id) do
    Repo.exists?(from(a in Agent, where: a.id == ^agent_id and a.workers == "shared"))
  end

  @doc """
  The ids of the account's live Agents that shared workers may serve
  (`workers: "shared"`), within `scope`.
  """
  def shared_ids(account_id, scope \\ :all) do
    from(a in Agent,
      where: a.account_id == ^account_id and a.workers == "shared" and is_nil(a.archived_at),
      order_by: [asc: a.id],
      select: a.id
    )
    |> scope_query_ids(scope)
    |> Repo.all()
  end

  defp scope_query_ids(query, :all), do: query
  defp scope_query_ids(query, ids) when is_list(ids), do: where(query, [a], a.id in ^ids)

  # Shared workers hold the list of Agents they serve; tell the registry
  # when that list may have changed (an Agent created, switched, archived
  # or restored).
  defp workers_changed({:ok, %Agent{account_id: account_id}}),
    do: Norns.Workers.WorkerRegistry.refresh_shared(account_id)

  defp workers_changed(_), do: :ok

  @doc "The account's archived agents, latest first."
  def list_archived_agents(account_id) do
    Repo.all(from r in Agent, where: r.account_id == ^account_id and not is_nil(r.archived_at), order_by: [desc: r.archived_at])
  end

  @doc "Live (unarchived) subagent count per agent id."
  def subagent_counts(account_id) do
    from(a in Norns.Subagents.Subagent,
      where: a.account_id == ^account_id and is_nil(a.archived_at),
      group_by: a.agent_id,
      select: {a.agent_id, count(a.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Whether `scope` may see `agent_id`."
  def allowed?(:all, _agent_id), do: true
  def allowed?(ids, agent_id) when is_list(ids), do: agent_id in ids

  @doc "Narrow a query on a schema with a `agent_id` field to `scope`."
  def scope_query(query, :all), do: query
  def scope_query(query, ids) when is_list(ids), do: where(query, [x], x.agent_id in ^ids)

  @doc """
  Narrow a query on a schema with an `subagent_id` (triggers, hooks,
  conversations) to the subagents of `scope`.
  """
  def scope_by_subagent(query, :all), do: query

  def scope_by_subagent(query, ids) when is_list(ids) do
    subagents = from(a in Norns.Subagents.Subagent, where: a.agent_id in ^ids, select: a.id)
    where(query, [x], x.subagent_id in subquery(subagents))
  end

  @doc """
  Parse an agent scope a client gave for something that serves agents (a
  gard, a worker connection, a serverless worker): `"all"`, or a non-empty
  list of agent ids or slugs of this account. `{:ok, :all | ids}` or
  `{:error, message}`.
  """
  def parse_scope(_account_id, scope) when scope in ["all", :all], do: {:ok, :all}

  def parse_scope(account_id, refs) when is_list(refs) and refs != [] do
    agents = Enum.map(refs, &resolve(account_id, &1))

    if Enum.all?(agents, &match?(%Agent{}, &1)),
      do: {:ok, agents |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort()},
      else: {:error, "agent not found"}
  end

  def parse_scope(_account_id, _scope), do: {:error, "must be \"all\" or a non-empty list of realms"}

  @doc """
  Cast a client's `agents` (see `parse_scope/2`) onto a changeset's
  `agent_ids`. Left out on a new record: the account's default agent, where
  everything that predates agent-scoped workers lives.
  """
  def cast_agents(%Ecto.Changeset{} = changeset, attrs) do
    account_id = Ecto.Changeset.get_field(changeset, :account_id)
    ref = Map.get(attrs, "agents", Map.get(attrs, :agents, :missing))

    cond do
      is_nil(account_id) ->
        changeset

      ref == :missing and changeset.data.__meta__.state == :built and is_nil(changeset.data.agent_ids) ->
        Ecto.Changeset.put_change(changeset, :agent_ids, [default_agent!(account_id).id])

      ref == :missing ->
        changeset

      true ->
        case parse_scope(account_id, ref) do
          {:ok, scope} -> Ecto.Changeset.put_change(changeset, :agent_ids, to_column(scope))
          {:error, message} -> Ecto.Changeset.add_error(changeset, :agents, message)
        end
    end
  end

  @doc "Whether every agent `inner` covers is also covered by `outer`."
  def subset?(_inner, :all), do: true
  def subset?(:all, _outer), do: false
  def subset?(inner, outer) when is_list(inner) and is_list(outer), do: Enum.all?(inner, &(&1 in outer))

  @doc """
  An agent scope as stored in a `agent_ids` column (gards, serverless
  workers): NULL means every agent.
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
