defmodule Norns.Agents.Graph do
  @moduledoc """
  The agent graph of a realm: which agents launch which.

  An agent constellation is an entry-point agent and the sub-agents it
  launches, and theirs. Nothing new is configured to describe one. The graph
  is read from what already exists:

    * **allowed** edges — an agent whose `subagents` policy is an allowlist
      names the agents it may launch. Open-mode agents may launch anyone in
      the realm, which says nothing about intent, so they add no allowed edges.
    * **observed** edges — a run records the run that started it
      (`origin_run_id`: a `launch_agent` parent, or a run whose tool called
      the API), so every pair of agents where that has happened is an edge,
      with a count.

  An edge can be both. Launches can't cross realms, so a realm's graph is
  closed.

  ## Roles

  An agent with an edge into it — something may launch it, or has — is a
  `"subagent"`; any other agent is an `"entry_point"`. The agent's `role`
  column pins either when the guess is wrong, for example a sub-agent whose
  parent is open-mode and hasn't launched it yet, or one that is also
  triggered directly. Roles are derived rather than declared so that existing
  constellations read correctly with no configuration and can't drift out of
  date as allowlists change.
  """

  import Ecto.Query

  alias Norns.Agents.{Agent, SubagentPolicy}
  alias Norns.Repo
  alias Norns.Runs.Run

  defstruct nodes: [], edges: [], front_doors: MapSet.new()

  @type node_t :: %{agent: %Agent{}, role: String.t(), role_source: :declared | :derived}
  @type edge :: %{from: integer(), to: integer(), allowed: boolean(), launches: non_neg_integer()}
  @type t :: %__MODULE__{nodes: [node_t()], edges: [edge()], front_doors: MapSet.t()}

  @doc "The graph of one realm's live agents."
  @spec for_realm(integer(), integer()) :: t()
  def for_realm(tenant_id, realm_id) do
    agents = Repo.all(from a in Agent, where: a.tenant_id == ^tenant_id and a.realm_id == ^realm_id and is_nil(a.archived_at), order_by: a.name)
    build(agents, launches(tenant_id, [realm_id]), front_doors(tenant_id, [realm_id]))
  end

  @doc "The graph of the realm `agent` lives in."
  @spec for_agent(Agent.t()) :: t()
  def for_agent(%Agent{} = agent), do: for_realm(agent.tenant_id, agent.realm_id)

  @doc """
  The graph over every realm the given agents live in. Edges never cross
  realms, so this is the realms' graphs side by side. It holds every live
  agent of those realms, not only the ones given: an allowlist elsewhere in
  the realm is what makes an agent a sub-agent.
  """
  @spec for_agents([Agent.t()]) :: t()
  def for_agents([]), do: %__MODULE__{}

  def for_agents([%Agent{tenant_id: tenant_id} | _] = agents) do
    realm_ids = agents |> Enum.map(& &1.realm_id) |> Enum.uniq()
    all = Repo.all(from a in Agent, where: a.tenant_id == ^tenant_id and a.realm_id in ^realm_ids and is_nil(a.archived_at))
    build(all, launches(tenant_id, realm_ids), front_doors(tenant_id, realm_ids))
  end

  @doc "Each agent's role, by agent id."
  @spec roles(t()) :: %{integer() => String.t()}
  def roles(%__MODULE__{} = graph), do: Map.new(graph.nodes, &{&1.agent.id, &1.role})

  @doc "How many other agents `agent_id` can reach: the size of its constellation, less itself."
  @spec reach_count(t(), integer()) :: non_neg_integer()
  def reach_count(%__MODULE__{} = graph, agent_id), do: length(reachable(graph, agent_id).nodes) - 1

  @doc """
  Build a graph from agents, observed `{parent_agent_id, child_agent_id,
  count}` launches, and the ids of agents something outside the realm
  started (a front door: the API, a trigger, a webhook). An agent with an
  edge into it is a sub-agent unless it is also a front door.
  """
  @spec build([Agent.t()], [{integer(), integer(), non_neg_integer()}], MapSet.t()) :: t()
  def build(agents, launches, front_doors \\ MapSet.new()) do
    ids = MapSet.new(agents, & &1.id)
    by_realm_name = Map.new(agents, &{{&1.realm_id, &1.name}, &1.id})

    allowed =
      for agent <- agents,
          policy <- [SubagentPolicy.from_config(agent.model_config)],
          policy.mode == :allowlist,
          name <- policy.allowed_agents,
          to <- List.wrap(Map.get(by_realm_name, {agent.realm_id, name})),
          to != agent.id,
          into: MapSet.new(),
          do: {agent.id, to}

    observed =
      for {from, to, count} <- launches,
          from != to and MapSet.member?(ids, from) and MapSet.member?(ids, to),
          into: %{},
          do: {{from, to}, count}

    edges =
      allowed
      |> MapSet.union(MapSet.new(Map.keys(observed)))
      |> Enum.map(fn {from, to} = key ->
        %{from: from, to: to, allowed: MapSet.member?(allowed, key), launches: Map.get(observed, key, 0)}
      end)
      |> Enum.sort_by(&{&1.from, &1.to})

    targets = MapSet.new(edges, & &1.to)

    nodes =
      Enum.map(agents, fn agent ->
        case agent.role do
          role when role in ["entry_point", "subagent"] ->
            %{agent: agent, role: role, role_source: :declared}

          _ ->
            %{agent: agent, role: derive(targets, front_doors, agent.id), role_source: :derived}
        end
      end)

    %__MODULE__{nodes: nodes, edges: edges, front_doors: front_doors}
  end

  @doc """
  The part of the graph reachable from `agent_id`: the agent, everything it
  may launch or has launched, and so on down.
  """
  @spec reachable(t(), integer()) :: t()
  def reachable(%__MODULE__{} = graph, agent_id) do
    children = Enum.group_by(graph.edges, & &1.from, & &1.to)
    seen = walk([agent_id], children, MapSet.new([agent_id]))

    %__MODULE__{
      nodes: Enum.filter(graph.nodes, &MapSet.member?(seen, &1.agent.id)),
      edges: Enum.filter(graph.edges, &(MapSet.member?(seen, &1.from) and MapSet.member?(seen, &1.to)))
    }
  end

  defp walk([], _children, seen), do: seen

  defp walk([id | rest], children, seen) do
    next = children |> Map.get(id, []) |> Enum.reject(&MapSet.member?(seen, &1))
    walk(rest ++ next, children, Enum.into(next, seen))
  end

  @doc "The agents with an edge into `agent_id`."
  @spec parents(t(), integer()) :: [Agent.t()]
  def parents(%__MODULE__{} = graph, agent_id) do
    from_ids = for %{to: ^agent_id, from: from} <- graph.edges, into: MapSet.new(), do: from
    for %{agent: agent} <- graph.nodes, MapSet.member?(from_ids, agent.id), do: agent
  end

  @doc """
  The role `agent_id` has when nothing pins it: a sub-agent when an edge
  points at it and nothing outside the realm starts it.
  """
  @spec derived_role(t(), integer()) :: String.t()
  def derived_role(%__MODULE__{} = graph, agent_id) do
    derive(MapSet.new(graph.edges, & &1.to), graph.front_doors, agent_id)
  end

  defp derive(targets, front_doors, id) do
    if MapSet.member?(targets, id) and not MapSet.member?(front_doors, id), do: "subagent", else: "entry_point"
  end

  @doc "The node for `agent_id`, or nil."
  def get_node(%__MODULE__{} = graph, agent_id), do: Enum.find(graph.nodes, &(&1.agent.id == agent_id))

  @doc """
  Place nodes for drawing, left to right: entry points (and anything only a
  cycle reaches) in column 0, every other agent one column past its nearest
  launcher. Returns `%{agent_id => {column, row}}` plus the column and row counts.
  """
  @spec layout(t()) :: %{positions: %{integer() => {non_neg_integer(), non_neg_integer()}}, columns: non_neg_integer(), rows: non_neg_integer()}
  def layout(%__MODULE__{nodes: []}), do: %{positions: %{}, columns: 0, rows: 0}

  def layout(%__MODULE__{} = graph) do
    children = Enum.group_by(graph.edges, & &1.from, & &1.to)
    targets = MapSet.new(graph.edges, & &1.to)
    names = Map.new(graph.nodes, &{&1.agent.id, &1.agent.name})

    roots =
      graph.nodes
      |> Enum.filter(&(&1.role == "entry_point" or not MapSet.member?(targets, &1.agent.id)))
      |> Enum.map(& &1.agent.id)
      |> Enum.sort_by(&names[&1])

    columns = bfs(roots, children, Map.new(roots, &{&1, 0}))

    # Anything left is only reachable through a cycle with no way in: start
    # it in column 0 and place what it reaches after it.
    columns =
      graph.nodes
      |> Enum.map(& &1.agent.id)
      |> Enum.sort_by(&names[&1])
      |> Enum.reduce(columns, fn id, acc ->
        if Map.has_key?(acc, id), do: acc, else: bfs([id], children, Map.put(acc, id, 0))
      end)

    # Order each column by where its launchers sit, so edges cross less.
    {positions, _} =
      columns
      |> Enum.group_by(fn {_id, col} -> col end, fn {id, _col} -> id end)
      |> Enum.sort()
      |> Enum.reduce({%{}, %{}}, fn {col, ids}, {positions, rows_by_id} ->
        parents_of = fn id -> for %{from: f, to: ^id} <- graph.edges, Map.has_key?(rows_by_id, f), do: rows_by_id[f] end

        ordered =
          Enum.sort_by(ids, fn id ->
            case parents_of.(id) do
              [] -> {1, 0, names[id]}
              rows -> {0, Enum.sum(rows) / length(rows), names[id]}
            end
          end)

        ordered
        |> Enum.with_index()
        |> Enum.reduce({positions, rows_by_id}, fn {id, row}, {p, r} ->
          {Map.put(p, id, {col, row}), Map.put(r, id, row)}
        end)
      end)

    {cols, rows} =
      Enum.reduce(positions, {0, 0}, fn {_id, {c, r}}, {mc, mr} -> {max(mc, c + 1), max(mr, r + 1)} end)

    %{positions: positions, columns: cols, rows: rows}
  end

  defp bfs([], _children, columns), do: columns

  defp bfs([id | rest], children, columns) do
    col = columns[id]
    next = children |> Map.get(id, []) |> Enum.reject(&Map.has_key?(columns, &1))
    bfs(rest ++ next, children, Enum.reduce(next, columns, &Map.put(&2, &1, col + 1)))
  end

  # Agents with a run that something outside the realm started. Runs from
  # before origins were kept have no origin kind and say nothing either way;
  # a message typed on the dashboard is someone trying the agent out.
  defp front_doors(tenant_id, realm_ids) do
    Repo.all(
      from r in Run,
        where:
          r.tenant_id == ^tenant_id and r.realm_id in ^realm_ids and is_nil(r.origin_run_id) and
            is_nil(r.parent_run_id) and fragment("?->>'kind'", r.origin) not in ["dashboard", "retry", "fork"],
        distinct: true,
        select: r.agent_id
    )
    |> MapSet.new()
  end

  # Observed launches: one row per parent agent → child agent pair.
  defp launches(tenant_id, realm_ids) do
    Repo.all(
      from c in Run,
        join: p in Run,
        # origin_run_id covers launches and runs a tool started through the
        # API; runs from before it was kept only have parent_run_id.
        on: p.id == coalesce(c.origin_run_id, c.parent_run_id),
        where: c.tenant_id == ^tenant_id and c.realm_id in ^realm_ids,
        group_by: [p.agent_id, c.agent_id],
        select: {p.agent_id, c.agent_id, count(c.id)}
    )
  end
end
