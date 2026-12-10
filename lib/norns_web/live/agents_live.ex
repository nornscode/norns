defmodule NornsWeb.AgentsLive do
  use NornsWeb, :live_view

  import NornsWeb.AgentGraph, only: [role_badge: 1]

  alias Norns.Agents
  alias Norns.Agents.{Graph, Registry}

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Agents")

    case load_tenant(session) do
      {:ok, tenant} ->
        agents = Agents.list_agents(tenant.id)

        if connected?(socket) do
          Enum.each(agents, fn a ->
            Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{a.id}")
          end)
        end

        {:ok,
         socket
         |> assign(
           tenant: tenant,
           current_tenant: tenant,
           agent_states: build_states(agents, tenant),
           realms: Norns.Realms.list_realms(tenant.id),
           show_subagents: false,
           realm_filter: nil,
           show_create: false,
           create_error: nil
         )
         |> assign_agents(agents)}

      :error ->
        {:ok,
         assign(socket,
           tenant: nil,
           current_tenant: nil,
           agents: [],
           all_agents: [],
           graph: %Graph{},
           roles: %{},
           agent_states: %{},
           realms: [],
           show_subagents: false,
           realm_filter: nil,
           hidden_subagents: 0,
           show_create: false,
           create_error: nil
         )}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @tenant == nil do %>
      <div class="max-w-sm mx-auto mt-20">
        <h2 class="text-lg text-gray-900 dark:text-white mb-4">Sign in</h2>
        <form action="/" method="get" class="space-y-3">
          <div>
            <label class="text-xs text-gray-500 block mb-1">API Key</label>
            <input type="text" name="token" placeholder="nrn_..."
              class="w-full bg-gray-50 dark:bg-gray-900 border border-gray-300 dark:border-gray-700 rounded px-3 py-2 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
          </div>
          <button type="submit"
            class="w-full bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium text-sm py-2 rounded hover:bg-gray-800 dark:hover:bg-gray-200">
            Sign in
          </button>
        </form>
      </div>
    <% else %>
      <div class="flex items-center justify-between mb-6">
        <h1 class="text-xl font-bold text-gray-900 dark:text-white">Agents</h1>
        <div class="flex items-center gap-3">
          <span class="text-xs text-gray-500 dark:text-gray-600"><%= length(@agents) %> agents</span>
          <button phx-click="toggle_create"
            class="text-xs text-blue-600 dark:text-blue-400 hover:text-blue-700 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-900 px-2 py-1 rounded">
            + new agent
          </button>
        </div>
      </div>

      <%!-- Filters --%>
      <div id="agent-filters" class="flex flex-wrap items-center gap-4 mb-4 text-xs">
        <div class="flex items-center rounded border border-gray-300 dark:border-gray-700 overflow-hidden">
          <.link patch={filter_path(@realm_filter, false)} id="filter-entry-points"
            class={["px-2 py-1", if(@show_subagents, do: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300", else: "bg-gray-200 dark:bg-gray-800 text-gray-900 dark:text-white")]}>
            entry points
          </.link>
          <.link patch={filter_path(@realm_filter, true)} id="filter-all"
            class={["px-2 py-1 border-l border-gray-300 dark:border-gray-700", if(@show_subagents, do: "bg-gray-200 dark:bg-gray-800 text-gray-900 dark:text-white", else: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300")]}>
            include sub-agents
          </.link>
        </div>
        <%= if length(@realms) > 1 do %>
          <div class="flex items-center gap-2">
            <span class="text-gray-500">realm</span>
            <.link patch={filter_path(nil, @show_subagents)}
              class={if(@realm_filter == nil, do: "text-gray-900 dark:text-white", else: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300")}>all</.link>
            <%= for realm <- @realms do %>
              <.link patch={filter_path(realm.slug, @show_subagents)}
                class={if(@realm_filter == realm.slug, do: "text-purple-700 dark:text-purple-400", else: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300")}><%= realm.slug %></.link>
            <% end %>
          </div>
        <% end %>
        <%= if @hidden_subagents > 0 do %>
          <span class="text-gray-500 dark:text-gray-600"><%= @hidden_subagents %> sub-<%= if @hidden_subagents == 1, do: "agent", else: "agents" %> hidden</span>
        <% end %>
      </div>

      <%!-- Create agent form --%>
      <%= if @show_create do %>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-4">
          <%= if @create_error do %>
            <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-3 text-xs">
              <%= @create_error %>
            </div>
          <% end %>
          <form phx-submit="create_agent" class="space-y-3">
            <div class="grid grid-cols-2 gap-3">
              <div>
                <label class="text-xs text-gray-500 block mb-1">Name</label>
                <input type="text" name="name" required placeholder="my-agent"
                  class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
              </div>
              <div>
                <label class="text-xs text-gray-500 block mb-1">Model</label>
                <input type="text" name="model" value="claude-sonnet-5" placeholder="claude-sonnet-5"
                  class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
              </div>
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Realm</label>
              <select name="realm_id"
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
                <%= for realm <- @realms do %>
                  <option value={realm.id} selected={realm.slug == "default"}><%= realm.name %> (<%= realm.slug %>)</option>
                <% end %>
              </select>
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">System prompt</label>
              <textarea name="system_prompt" rows="3" required placeholder="You are a helpful assistant."
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500"></textarea>
            </div>
            <div class="flex items-center gap-2">
              <button type="submit"
                class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-1.5 rounded hover:bg-gray-800 dark:hover:bg-gray-200">
                Create
              </button>
              <button type="button" phx-click="toggle_create"
                class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-400 px-3 py-1.5">
                Cancel
              </button>
            </div>
          </form>
        </div>
      <% end %>

      <%!-- Agent list --%>
      <%= if @all_agents == [] and not @show_create do %>
        <p class="text-gray-500 text-sm">No agents yet. Click "+ new agent" to create one.</p>
      <% end %>
      <%= if @all_agents != [] and @agents == [] do %>
        <p class="text-gray-500 text-sm">No agents match.</p>
      <% else %>
        <div class="space-y-2">
          <%= for agent <- @agents do %>
            <% state = Map.get(@agent_states, agent.id) %>
            <div class="flex items-center justify-between bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-4 py-3">
              <div class="flex items-center gap-3">
                <span class={["w-2 h-2 rounded-full", status_color(state)]}>
                </span>
                <.link navigate={"/agents/#{agent.id}"} class="text-gray-900 dark:text-white hover:text-blue-600 dark:hover:text-blue-400">
                  <%= agent.name %>
                </.link>
                <span class="text-xs text-gray-500 dark:text-gray-600"><%= agent.model %></span>
                <%= if length(@realms) > 1 do %>
                  <.link navigate={"/realms/#{agent.realm_id}"} class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5 hover:border-purple-400"><%= realm_slug(@realms, agent.realm_id) %></.link>
                <% end %>
                <%= if @roles[agent.id] == "subagent" do %>
                  <.role_badge role="subagent" />
                  <% parents = Graph.parents(@graph, agent.id) %>
                  <%= if parents != [] do %>
                    <span class="text-xs text-gray-500 dark:text-gray-600 truncate">&larr; <%= Enum.map_join(parents, ", ", & &1.name) %></span>
                  <% end %>
                <% else %>
                  <% reach = Graph.reach_count(@graph, agent.id) %>
                  <%= if reach > 0 do %>
                    <span class="text-xs text-gray-500 dark:text-gray-600" title="sub-agents it may launch or has launched, all the way down">+<%= reach %> sub-<%= if reach == 1, do: "agent", else: "agents" %></span>
                  <% end %>
                <% end %>
              </div>
              <span class="text-xs text-gray-500">
                <%= if state && state.status not in [:stopped, :idle, nil], do: "step #{state.step}", else: agent.status %>
              </span>
            </div>
          <% end %>
        </div>
      <% end %>
    <% end %>
    """
  end

  @impl true
  def handle_params(params, _uri, socket) do
    realm_filter =
      case params["realm"] do
        slug when is_binary(slug) and slug != "" -> if(Enum.any?(socket.assigns.realms, &(&1.slug == slug)), do: slug)
        _ -> nil
      end

    socket = assign(socket, show_subagents: params["subagents"] in ["1", "true", "show"], realm_filter: realm_filter)
    {:noreply, apply_filters(socket)}
  end

  @impl true
  def handle_event("toggle_create", _params, socket) do
    {:noreply, assign(socket, show_create: !socket.assigns.show_create, create_error: nil)}
  end

  def handle_event("create_agent", params, socket) do
    tenant = socket.assigns.tenant

    attrs = %{
      tenant_id: tenant.id,
      name: String.trim(params["name"] || ""),
      system_prompt: String.trim(params["system_prompt"] || ""),
      model: String.trim(params["model"] || "claude-sonnet-5"),
      status: "idle"
    }

    attrs =
      case params["realm_id"] do
        id when id in [nil, ""] -> attrs
        id -> Map.put(attrs, :realm_id, id)
      end

    case Agents.create_agent(attrs) do
      {:ok, _agent} ->
        {:noreply, socket |> assign(show_create: false, create_error: nil) |> refresh()}

      {:error, changeset} ->
        error =
          changeset
          |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
          |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{Enum.join(v, ", ")}" end)

        {:noreply, assign(socket, create_error: error)}
    end
  end

  @impl true
  def handle_info({event, _payload}, socket)
      when event in [:agent_started, :completed, :error, :agent_resumed] do
    {:noreply, refresh(socket)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp refresh(socket) do
    agents = Agents.list_agents(socket.assigns.tenant.id)
    socket |> assign(agent_states: build_states(agents, socket.assigns.tenant)) |> assign_agents(agents)
  end

  # Every live agent, the graph over them, and the filtered list shown.
  defp assign_agents(socket, agents) do
    graph = Graph.for_agents(agents)
    socket |> assign(all_agents: agents, graph: graph, roles: Graph.roles(graph)) |> apply_filters()
  end

  defp apply_filters(%{assigns: %{all_agents: all, roles: roles, show_subagents: show}} = socket) do
    in_realm = Enum.filter(all, &in_realm?(socket, &1))
    entry_points = Enum.reject(in_realm, &(roles[&1.id] == "subagent"))

    if show,
      do: assign(socket, agents: in_realm, hidden_subagents: 0),
      else: assign(socket, agents: entry_points, hidden_subagents: length(in_realm) - length(entry_points))
  end

  defp apply_filters(socket), do: socket

  defp in_realm?(%{assigns: %{realm_filter: nil}}, _agent), do: true
  defp in_realm?(socket, agent), do: realm_slug(socket.assigns.realms, agent.realm_id) == socket.assigns.realm_filter

  defp filter_path(realm, show_subagents) do
    query = Enum.reject([realm: realm, subagents: show_subagents && "1"], fn {_k, v} -> v in [nil, false] end)
    if query == [], do: "/", else: "/?" <> URI.encode_query(query)
  end

  defp build_states(agents, tenant) do
    Map.new(agents, fn agent ->
      state =
        case Registry.lookup(tenant.id, agent.id) do
          {:ok, pid} ->
            try do
              Agents.Process.get_state(pid)
            catch
              :exit, _ -> %{status: :running, step: "?"}
            end
          :error -> %{status: :stopped, step: 0}
        end

      {agent.id, state}
    end)
  end

  defp realm_slug(realms, realm_id) do
    case Enum.find(realms, &(&1.id == realm_id)) do
      nil -> "?"
      realm -> realm.slug
    end
  end

  defp status_color(%{status: :running}), do: "bg-green-400 animate-pulse-dot"
  defp status_color(%{status: :idle}), do: "bg-blue-400"
  defp status_color(_), do: "bg-gray-400 dark:bg-gray-600"

  defp load_tenant(%{"tenant_id" => tenant_id}) do
    {:ok, Norns.Tenants.get_tenant!(tenant_id)}
  rescue
    _ -> :error
  end

  defp load_tenant(_), do: :error
end
