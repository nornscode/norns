defmodule NornsWeb.RealmLive do
  @moduledoc """
  One realm: its agent graph, entry points on the left and the sub-agents
  they launch to the right. See `Norns.Agents.Graph` for where the edges
  come from.

  The page is live: it listens on the realm's run topic
  (`Norns.Runs.realm_topic/1`), and agents with a run going light up, as do
  the edges a running sub-agent was launched along.
  """

  use NornsWeb, :live_view

  import NornsWeb.AgentGraph

  alias Norns.Agents.Graph
  alias Norns.Realms
  alias Norns.Runs
  alias Norns.Runs.{Run, Story}

  import Ecto.Query, only: [from: 2]

  # Runs report every step; redraw at most this often.
  @refresh_ms 250

  @impl true
  def mount(%{"id" => id}, session, socket) do
    with {:ok, tenant} <- load_tenant(session),
         %{} = realm <- Realms.get_realm(tenant.id, id) do
      if connected?(socket), do: Phoenix.PubSub.subscribe(Norns.PubSub, Runs.realm_topic(realm.id))

      {:ok,
       socket
       |> assign(tenant: tenant, current_tenant: tenant, realm: realm, page_title: realm.name, refresh_queued: false)
       |> load()}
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
        <.agent_graph graph={@graph} id="realm-graph" activity={@activity} live_edges={@live_edges} />
      </div>
      <.graph_legend />
    <% end %>

    <div id="realm-live" class="mt-8">
      <h2 class="flex items-center gap-2 text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">
        Running now
        <span class="w-1.5 h-1.5 rounded-full bg-green-500 animate-pulse-dot" title="live"></span>
      </h2>
      <%= if @active_runs == [] do %>
        <p class="text-xs text-gray-500">Nothing running. Runs show up here, and on the graph, as they start.</p>
      <% else %>
        <div class="space-y-1">
          <%= for run <- @active_runs do %>
            <.link navigate={"/agents/#{run.agent_id}/runs/#{run.id}"} data-run={run.id}
              class="flex items-center gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 hover:border-gray-300 dark:hover:border-gray-700">
              <span class={["w-2 h-2 rounded-full animate-pulse-dot", if(run.status == "waiting", do: "bg-yellow-400", else: "bg-blue-400")]}></span>
              <span class="text-sm text-gray-900 dark:text-white"><%= run.agent && run.agent.name %></span>
              <span class="text-xs text-gray-500">Run #<%= run.id %> · <%= run.status %></span>
              <%= if cause = Story.cause_id(run) do %>
                <span class="text-xs text-gray-500">from run #<%= cause %></span>
              <% end %>
              <span class="ml-auto text-xs text-gray-500"><.local_time id={"realm-run-#{run.id}-at"} at={run.inserted_at} format="time" /></span>
            </.link>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  @impl true
  def handle_info({:run_activity, _}, %{assigns: %{refresh_queued: true}} = socket), do: {:noreply, socket}

  def handle_info({:run_activity, _}, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, assign(socket, refresh_queued: true)}
  end

  def handle_info(:refresh, socket), do: {:noreply, socket |> assign(refresh_queued: false) |> load()}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # The graph is reloaded too: a first launch turns a dashed edge solid.
  defp load(socket) do
    %{tenant: tenant, realm: realm} = socket.assigns
    graph = Graph.for_realm(tenant.id, realm.id)
    active = Runs.active_runs(tenant.id, realm.id)

    assign(socket,
      graph: graph,
      entry_points: Enum.count(graph.nodes, &(&1.role == "entry_point")),
      subagents: Enum.count(graph.nodes, &(&1.role == "subagent")),
      active_runs: active,
      activity: activity(active),
      live_edges: live_edges(active)
    )
  end

  defp activity(runs) do
    runs
    |> Enum.group_by(& &1.agent_id)
    |> Map.new(fn {agent_id, runs} ->
      {agent_id, %{running: Enum.count(runs, &(&1.status == "running")), waiting: Enum.count(runs, &(&1.status == "waiting"))}}
    end)
  end

  # A running run lights the edge from the agent of the run that caused it.
  defp live_edges(runs) do
    causes = runs |> Enum.filter(&(&1.status == "running")) |> Enum.map(&{Story.cause_id(&1), &1.agent_id}) |> Enum.reject(&is_nil(elem(&1, 0)))
    ids = Enum.map(causes, &elem(&1, 0))
    agent_of = if ids == [], do: %{}, else: Map.new(Norns.Repo.all(from r in Run, where: r.id in ^ids, select: {r.id, r.agent_id}))

    for {cause, to} <- causes, from = agent_of[cause], into: MapSet.new(), do: {from, to}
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
