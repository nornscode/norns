defmodule NornsWeb.SubagentsLive do
  use NornsWeb, :live_view

  import NornsWeb.SubagentGraph, only: [role_badge: 1]

  alias Norns.Subagents
  alias Norns.Subagents.{Graph, Registry}

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Subagents")

    case load_account(session) do
      {:ok, account} ->
        subagents = Subagents.list_subagents(account.id)

        if connected?(socket) do
          Enum.each(subagents, fn a ->
            Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{a.id}")
          end)
        end

        {:ok,
         socket
         |> assign(
           account: account,
           current_account: account,
           subagent_states: build_states(subagents, account),
           agents: Norns.Agents.list_agents(account.id),
           show_subagents: false,
           agent_filter: nil,
           show_create: false,
           create_error: nil
         )
         |> assign_subagents(subagents)}

      :error ->
        {:ok,
         assign(socket,
           account: nil,
           current_account: nil,
           subagents: [],
           all_subagents: [],
           graph: %Graph{},
           roles: %{},
           subagent_states: %{},
           agents: [],
           show_subagents: false,
           agent_filter: nil,
           hidden_subagents: 0,
           show_create: false,
           create_error: nil
         )}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @account == nil do %>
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
      <div class="flex flex-wrap items-center justify-between gap-3 mb-6">
        <h1 class="page-title">Subagents</h1>
        <div class="flex items-center gap-3">
          <span class="text-xs text-gray-500 dark:text-gray-600"><%= length(@subagents) %> subagents</span>
          <button phx-click="toggle_create"
            class="text-xs text-blue-600 dark:text-blue-400 hover:text-blue-700 dark:hover:text-blue-300 border border-blue-300 dark:border-blue-900 px-2 py-1 rounded">
            + new subagent
          </button>
        </div>
      </div>

      <%!-- Filters --%>
      <div id="agent-filters" class="flex flex-wrap items-center gap-x-4 gap-y-2 mb-4 text-xs">
        <div class="flex items-center rounded border border-gray-300 dark:border-gray-700 overflow-hidden">
          <.link patch={filter_path(@agent_filter, false)} id="filter-entry-points"
            class={["px-2 py-1", if(@show_subagents, do: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300", else: "bg-gray-200 dark:bg-gray-800 text-gray-900 dark:text-white")]}>
            entry points
          </.link>
          <.link patch={filter_path(@agent_filter, true)} id="filter-all"
            class={["px-2 py-1 border-l border-gray-300 dark:border-gray-700", if(@show_subagents, do: "bg-gray-200 dark:bg-gray-800 text-gray-900 dark:text-white", else: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300")]}>
            include sub-agents
          </.link>
        </div>
        <%= if length(@agents) > 1 do %>
          <div class="flex items-center gap-2">
            <span class="text-gray-500">agent</span>
            <.link patch={filter_path(nil, @show_subagents)}
              class={if(@agent_filter == nil, do: "text-gray-900 dark:text-white", else: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300")}>all</.link>
            <%= for agent <- @agents do %>
              <.link patch={filter_path(agent.slug, @show_subagents)}
                class={if(@agent_filter == agent.slug, do: "text-purple-700 dark:text-purple-400", else: "text-gray-500 hover:text-gray-700 dark:hover:text-gray-300")}><%= agent.slug %></.link>
            <% end %>
          </div>
        <% end %>
        <%= if @hidden_subagents > 0 do %>
          <span class="text-gray-500 dark:text-gray-600"><%= @hidden_subagents %> sub-<%= if @hidden_subagents == 1, do: "agent", else: "agents" %> hidden</span>
        <% end %>
      </div>

      <%!-- Create subagent form --%>
      <%= if @show_create do %>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 mb-4">
          <%= if @create_error do %>
            <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-3 text-xs">
              <%= @create_error %>
            </div>
          <% end %>
          <form phx-submit="create_agent" class="space-y-3">
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <div>
                <label class="text-xs text-gray-500 block mb-1">Name</label>
                <input type="text" name="name" required placeholder="my-subagent"
                  class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
              </div>
              <div>
                <label class="text-xs text-gray-500 block mb-1">Model</label>
                <input type="text" name="model" value="claude-sonnet-5" placeholder="claude-sonnet-5"
                  class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white placeholder-gray-400 dark:placeholder-gray-600 focus:outline-none focus:border-gray-500" />
              </div>
            </div>
            <div>
              <label class="text-xs text-gray-500 block mb-1">Agent</label>
              <select name="agent_id"
                class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
                <%= for agent <- @agents do %>
                  <option value={agent.id} selected={agent.slug == "default"}><%= agent.name %> (<%= agent.slug %>)</option>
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

      <%!-- Subagent list --%>
      <%= if @all_subagents == [] and not @show_create do %>
        <p class="text-gray-500 text-sm">No subagents yet. Click "+ new subagent" to create one.</p>
      <% end %>
      <%= if @all_subagents != [] and @subagents == [] do %>
        <p class="text-gray-500 text-sm">No subagents match.</p>
      <% else %>
        <div class="space-y-2">
          <%= for subagent <- @subagents do %>
            <% state = Map.get(@subagent_states, subagent.id) %>
            <div class="flex items-center justify-between gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-3">
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1 min-w-0">
                <span class={["w-2 h-2 rounded-full shrink-0", status_color(state)]}>
                </span>
                <.link navigate={"/subagents/#{subagent.id}"} class="font-mono text-[13px] font-medium text-gray-900 dark:text-white hover:text-blue-600 dark:hover:text-blue-400 [overflow-wrap:anywhere]">
                  <%= subagent.name %>
                </.link>
                <span class="font-mono text-xs text-gray-500 dark:text-gray-600"><%= subagent.model %></span>
                <%= if length(@agents) > 1 do %>
                  <.link navigate={"/agents/#{agent_slug(@agents, subagent.agent_id)}"} class="font-mono text-[11px] text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5 hover:border-purple-400"><%= agent_slug(@agents, subagent.agent_id) %></.link>
                <% end %>
                <%= if @roles[subagent.id] == "subagent" do %>
                  <.role_badge role="subagent" />
                  <% parents = Graph.parents(@graph, subagent.id) %>
                  <%= if parents != [] do %>
                    <span class="text-xs text-gray-500 dark:text-gray-600 truncate">&larr; <%= Enum.map_join(parents, ", ", & &1.name) %></span>
                  <% end %>
                <% else %>
                  <% reach = Graph.reach_count(@graph, subagent.id) %>
                  <%= if reach > 0 do %>
                    <span class="text-xs text-gray-500 dark:text-gray-600" title="sub-agents it may launch or has launched, all the way down">+<%= reach %> sub-<%= if reach == 1, do: "agent", else: "agents" %></span>
                  <% end %>
                <% end %>
              </div>
              <span class="text-xs text-gray-500 shrink-0">
                <%= if state && state.status not in [:stopped, :idle, nil], do: "step #{state.step}", else: "idle" %>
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
    agent_filter =
      case params["agent"] do
        slug when is_binary(slug) and slug != "" -> if(Enum.any?(socket.assigns.agents, &(&1.slug == slug)), do: slug)
        _ -> nil
      end

    socket = assign(socket, show_subagents: params["subagents"] in ["1", "true", "show"], agent_filter: agent_filter)
    {:noreply, apply_filters(socket)}
  end

  @impl true
  def handle_event("toggle_create", _params, socket) do
    {:noreply, assign(socket, show_create: !socket.assigns.show_create, create_error: nil)}
  end

  def handle_event("create_agent", params, socket) do
    account = socket.assigns.account

    attrs = %{
      account_id: account.id,
      name: String.trim(params["name"] || ""),
      system_prompt: String.trim(params["system_prompt"] || ""),
      model: String.trim(params["model"] || "claude-sonnet-5")
    }

    attrs =
      case params["agent_id"] do
        id when id in [nil, ""] -> attrs
        id -> Map.put(attrs, :agent_id, id)
      end

    case Subagents.create_subagent(attrs) do
      {:ok, _subagent} ->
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
    subagents = Subagents.list_subagents(socket.assigns.account.id)
    socket |> assign(subagent_states: build_states(subagents, socket.assigns.account)) |> assign_subagents(subagents)
  end

  # Every live subagent, the graph over them, and the filtered list shown.
  defp assign_subagents(socket, subagents) do
    graph = Graph.for_subagents(subagents)
    socket |> assign(all_subagents: subagents, graph: graph, roles: Graph.roles(graph)) |> apply_filters()
  end

  defp apply_filters(%{assigns: %{all_subagents: all, roles: roles, show_subagents: show}} = socket) do
    in_agent = Enum.filter(all, &in_agent?(socket, &1))
    entry_points = Enum.reject(in_agent, &(roles[&1.id] == "subagent"))

    if show,
      do: assign(socket, subagents: in_agent, hidden_subagents: 0),
      else: assign(socket, subagents: entry_points, hidden_subagents: length(in_agent) - length(entry_points))
  end

  defp apply_filters(socket), do: socket

  defp in_agent?(%{assigns: %{agent_filter: nil}}, _subagent), do: true
  defp in_agent?(socket, subagent), do: agent_slug(socket.assigns.agents, subagent.agent_id) == socket.assigns.agent_filter

  defp filter_path(agent, show_subagents) do
    query = Enum.reject([agent: agent, subagents: show_subagents && "1"], fn {_k, v} -> v in [nil, false] end)
    if query == [], do: "/subagents", else: "/subagents?" <> URI.encode_query(query)
  end

  defp build_states(subagents, account) do
    Map.new(subagents, fn subagent ->
      state =
        case Registry.lookup(account.id, subagent.id) do
          {:ok, pid} ->
            try do
              Subagents.Process.get_state(pid)
            catch
              :exit, _ -> %{status: :running, step: "?"}
            end
          :error -> %{status: :stopped, step: 0}
        end

      {subagent.id, state}
    end)
  end

  defp agent_slug(agents, agent_id) do
    case Enum.find(agents, &(&1.id == agent_id)) do
      nil -> "?"
      agent -> agent.slug
    end
  end

  defp status_color(%{status: :running}), do: "bg-green-400 animate-pulse-dot"
  defp status_color(%{status: :idle}), do: "bg-blue-400"
  defp status_color(_), do: "bg-gray-400 dark:bg-gray-600"

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
