defmodule Norns.Agents.GraphTest do
  use Norns.DataCase, async: true

  alias Norns.Agents.Graph
  alias Norns.{Realms, Runs}

  setup do
    tenant = create_tenant()

    lead =
      create_agent(tenant, %{
        name: "lead",
        model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["researcher", "writer", "ghost"]}}
      })

    researcher = create_agent(tenant, %{name: "researcher"})
    writer = create_agent(tenant, %{name: "writer"})
    # Open mode: may launch anyone, so only its launches count.
    roamer = create_agent(tenant, %{name: "roamer"})
    helper = create_agent(tenant, %{name: "helper"})
    loner = create_agent(tenant, %{name: "loner"})

    %{tenant: tenant, lead: lead, researcher: researcher, writer: writer, roamer: roamer, helper: helper, loner: loner}
  end

  defp launch(tenant, parent, child) do
    {:ok, parent_run} = Runs.create_run(%{tenant_id: tenant.id, agent_id: parent.id, trigger_type: "external"})

    {:ok, _} =
      Runs.create_run(%{tenant_id: tenant.id, agent_id: child.id, trigger_type: "subagent", parent_run_id: parent_run.id, depth: 1})
  end

  defp edge(graph, from, to), do: Enum.find(graph.edges, &(&1.from == from.id and &1.to == to.id))

  test "edges come from allowlists and from observed launches", ctx do
    launch(ctx.tenant, ctx.lead, ctx.researcher)
    launch(ctx.tenant, ctx.lead, ctx.researcher)
    launch(ctx.tenant, ctx.roamer, ctx.helper)

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)

    assert %{allowed: true, launches: 2} = edge(graph, ctx.lead, ctx.researcher)
    assert %{allowed: true, launches: 0} = edge(graph, ctx.lead, ctx.writer)
    assert %{allowed: false, launches: 1} = edge(graph, ctx.roamer, ctx.helper)
    # An allowlisted name with no agent behind it is not an edge.
    assert length(graph.edges) == 3

    roles = Graph.roles(graph)
    assert roles[ctx.lead.id] == "entry_point"
    assert roles[ctx.roamer.id] == "entry_point"
    assert roles[ctx.loner.id] == "entry_point"
    assert roles[ctx.researcher.id] == "subagent"
    assert roles[ctx.writer.id] == "subagent"
    assert roles[ctx.helper.id] == "subagent"
  end

  test "a run started by another run's tool is an edge, though not lineage", ctx do
    {:ok, asking} = Runs.create_run(%{tenant_id: ctx.tenant.id, agent_id: ctx.roamer.id, trigger_type: "message"})

    {:ok, _} =
      Runs.create_run(%{
        tenant_id: ctx.tenant.id,
        agent_id: ctx.loner.id,
        trigger_type: "message",
        origin_run_id: asking.id,
        origin: %{"kind" => "run", "run_id" => asking.id}
      })

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    assert %{allowed: false, launches: 1} = edge(graph, ctx.roamer, ctx.loner)
    assert Graph.roles(graph)[ctx.loner.id] == "subagent"
  end

  test "an agent a front door starts stays an entry point, even with edges into it", ctx do
    {:ok, asking} = Runs.create_run(%{tenant_id: ctx.tenant.id, agent_id: ctx.roamer.id, trigger_type: "message"})
    origin = fn attrs -> Map.merge(%{tenant_id: ctx.tenant.id, agent_id: ctx.loner.id, trigger_type: "message"}, attrs) end

    {:ok, _} = Runs.create_run(origin.(%{origin_run_id: asking.id, origin: %{"kind" => "run", "run_id" => asking.id}}))
    # Tried out on the dashboard: not a front door.
    {:ok, _} = Runs.create_run(origin.(%{origin: %{"kind" => "dashboard"}}))

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    assert Graph.roles(graph)[ctx.loner.id] == "subagent"

    {:ok, _} = Runs.create_run(origin.(%{origin: %{"kind" => "api", "source" => "signal"}}))

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    assert Graph.roles(graph)[ctx.loner.id] == "entry_point"
    assert Graph.derived_role(graph, ctx.loner.id) == "entry_point"
    assert edge(graph, ctx.roamer, ctx.loner)
  end

  test "a pinned role wins over the derived one", ctx do
    {:ok, _} = Norns.Agents.update_agent(ctx.writer, %{role: "entry_point"})
    {:ok, _} = Norns.Agents.update_agent(ctx.loner, %{role: "subagent"})

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    assert %{role: "entry_point", role_source: :declared} = Graph.get_node(graph, ctx.writer.id)
    assert %{role: "subagent", role_source: :declared} = Graph.get_node(graph, ctx.loner.id)
    assert %{role: "entry_point", role_source: :derived} = Graph.get_node(graph, ctx.lead.id)
    assert Graph.derived_role(graph, ctx.writer.id) == "subagent"
  end

  test "rejects an unknown role", ctx do
    assert {:error, changeset} = Norns.Agents.update_agent(ctx.writer, %{role: "boss"})
    assert %{role: [_]} = Ecto.Changeset.traverse_errors(changeset, fn {msg, _} -> msg end)
  end

  test "reachable follows edges down, through cycles", ctx do
    {:ok, researcher} =
      Norns.Agents.update_agent(ctx.researcher, %{model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["lead", "helper"]}}})

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    sub = Graph.reachable(graph, researcher.id)

    assert sub.nodes |> Enum.map(& &1.agent.name) |> Enum.sort() == ["helper", "lead", "researcher", "writer"]
    assert Graph.reach_count(graph, ctx.writer.id) == 0
    assert Graph.parents(graph, ctx.lead.id) |> Enum.map(& &1.name) == ["researcher"]

    # Cycles still lay out: every node gets a distinct cell.
    layout = Graph.layout(graph)
    assert map_size(layout.positions) == 6
    assert layout.positions |> Map.values() |> Enum.uniq() |> length() == 6
  end

  test "layout puts entry points first and children after their launcher", ctx do
    launch(ctx.tenant, ctx.researcher, ctx.helper)
    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    %{positions: pos, columns: 3} = Graph.layout(graph)

    assert {0, _} = pos[ctx.lead.id]
    assert {1, _} = pos[ctx.researcher.id]
    assert {2, _} = pos[ctx.helper.id]
  end

  test "another realm's agents and launches stay out", ctx do
    {:ok, other} = Realms.create_realm(ctx.tenant.id, %{"name" => "Other"})
    stranger = create_agent(ctx.tenant, %{name: "stranger", realm_id: other.id})

    graph = Graph.for_realm(ctx.tenant.id, ctx.lead.realm_id)
    refute Graph.get_node(graph, stranger.id)

    assert %{nodes: [%{agent: %{name: "stranger"}, role: "entry_point"}]} = Graph.for_realm(ctx.tenant.id, other.id)

    # for_agents spans the realms of the agents given.
    roles = Graph.roles(Graph.for_agents([stranger, ctx.writer]))
    assert roles[stranger.id] == "entry_point"
    assert roles[ctx.writer.id] == "subagent"
  end
end
