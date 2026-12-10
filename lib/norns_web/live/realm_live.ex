defmodule NornsWeb.RealmLive do
  @moduledoc """
  One realm: its agent graph, entry points on the left and the sub-agents
  they launch to the right. See `Norns.Agents.Graph` for where the edges
  come from.
  """

  use NornsWeb, :live_view

  import NornsWeb.AgentGraph

  alias Norns.Agents.Graph
  alias Norns.Realms

  @impl true
  def mount(%{"id" => id}, session, socket) do
    with {:ok, tenant} <- load_tenant(session),
         %{} = realm <- Realms.get_realm(tenant.id, id) do
      graph = Graph.for_realm(tenant.id, realm.id)

      {:ok,
       assign(socket,
         tenant: tenant,
         current_tenant: tenant,
         realm: realm,
         page_title: realm.name,
         graph: graph,
         entry_points: Enum.count(graph.nodes, &(&1.role == "entry_point")),
         subagents: Enum.count(graph.nodes, &(&1.role == "subagent"))
       )}
    else
      _ -> {:ok, push_navigate(assign(socket, current_tenant: nil), to: "/realms")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mb-6">
      <.link navigate="/realms" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400">&larr; realms</.link>
    </div>

    <div class="flex items-baseline gap-3 mb-1">
      <h1 class="text-xl font-bold text-gray-900 dark:text-white"><%= @realm.name %></h1>
      <code class="text-xs text-gray-500"><%= @realm.slug %></code>
    </div>
    <p class="text-xs text-gray-500 mb-6">
      <%= @entry_points %> entry <%= if @entry_points == 1, do: "point", else: "points" %>
      · <%= @subagents %> <%= if @subagents == 1, do: "sub-agent", else: "sub-agents" %>
      · <.link navigate={"/?realm=#{@realm.slug}"} class="hover:text-gray-700 dark:hover:text-gray-400">list agents &rarr;</.link>
    </p>

    <%= if @graph.nodes == [] do %>
      <p class="text-sm text-gray-500">No agents in this realm yet.</p>
    <% else %>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-3">
        <.agent_graph graph={@graph} id="realm-graph" />
      </div>
      <.graph_legend />
    <% end %>
    """
  end

  defp graph_legend(assigns) do
    ~H"""
    <p class="text-xs text-gray-500">
      Solid arrows are launches that happened (&times; count). Dashed arrows are allowed by the
      launcher's allowlist but never used. An agent something may launch, or has, is a sub-agent; set
      <code>role</code> on the agent to pin it.
    </p>
    """
  end

  defp load_tenant(%{"tenant_id" => tenant_id}) do
    {:ok, Norns.Tenants.get_tenant!(tenant_id)}
  rescue
    _ -> :error
  end

  defp load_tenant(_), do: :error
end
