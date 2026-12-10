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

  def list_agents(account_id) do
    Repo.all(from r in Agent, where: r.account_id == ^account_id, order_by: [asc: r.id])
  end

  @doc "The agents of `account_id` that `scope` may see."
  def list_agents(account_id, :all), do: list_agents(account_id)

  def list_agents(account_id, ids) when is_list(ids) do
    Repo.all(from r in Agent, where: r.account_id == ^account_id and r.id in ^ids, order_by: [asc: r.id])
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

  def create_agent(account_id, attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("account_id", account_id)

    %Agent{}
    |> Agent.changeset(attrs)
    |> Repo.insert()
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
  Delete an empty agent. The default agent stays, and so does any agent
  that still holds a subagent, archived or not: its runs are the log.
  """
  def delete_agent(account_id, ref) do
    case resolve(account_id, ref) do
      nil ->
        {:error, :not_found}

      %Agent{slug: @default_slug} ->
        {:error, :default_agent}

      agent ->
        if Repo.exists?(from a in Norns.Subagents.Subagent, where: a.agent_id == ^agent.id) do
          {:error, :not_empty}
        else
          Repo.delete(agent)
        end
    end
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
