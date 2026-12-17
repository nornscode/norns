defmodule NornsWeb.AgentsLive do
  @moduledoc """
  The account's agents: each one an app (Fulla, GoodHype) with its own
  subagents, runs, keys and isolation. Create one here, or push its
  definition (`PUT /api/v2/agents/:agent`).
  """

  use NornsWeb, :live_view

  alias Norns.Agents

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Agents")

    case load_account(session) do
      {:ok, account} ->
        {:ok,
         socket
         |> assign(account: account, current_account: account, agent_error: nil, force_id: nil, show_archived: false)
         |> load()}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil, agents: [], archived: [], counts: %{}, doors: %{})}
    end
  end

  @impl true
  def handle_event("create_agent", %{"name" => name} = params, socket) do
    attrs = %{"name" => String.trim(name), "slug" => String.trim(params["slug"] || "")}
    attrs = if attrs["slug"] == "", do: Map.delete(attrs, "slug"), else: attrs

    case Agents.create_agent(socket.assigns.account.id, attrs) do
      {:ok, _agent} -> {:noreply, socket |> assign(agent_error: nil) |> load()}
      {:error, changeset} -> {:noreply, assign(socket, agent_error: errors(changeset))}
    end
  end

  # Deletes an agent that never held a subagent; archives one that did,
  # with its subagents. Runs stay either way.
  def handle_event("delete_agent", %{"id" => id} = params, socket) do
    case Agents.delete_agent(socket.assigns.account.id, id, force: params["force"] == "true") do
      {:ok, _} -> {:noreply, socket |> assign(agent_error: nil, force_id: nil) |> load()}
      {:error, :active_run} -> {:noreply, assign(socket, agent_error: "A subagent there has a run under way.", force_id: id)}
      {:error, :default_agent} -> {:noreply, assign(socket, agent_error: "The default agent stays.", force_id: nil)}
      {:error, :not_found} -> {:noreply, load(socket)}
    end
  end

  def handle_event("toggle_archived", _params, socket) do
    {:noreply, assign(socket, show_archived: !socket.assigns.show_archived)}
  end

  def handle_event("restore_agent", %{"id" => id}, socket) do
    case Agents.restore_agent(socket.assigns.account.id, id) do
      {:ok, %{skipped: []}} ->
        {:noreply, socket |> assign(agent_error: nil) |> load()}

      {:ok, %{agent: agent, skipped: skipped}} ->
        msg = "Restored #{agent.name}, but these names are taken by live subagents, so they stay archived: #{Enum.join(skipped, ", ")}"
        {:noreply, socket |> assign(agent_error: msg, force_id: nil) |> load()}

      {:error, :not_found} ->
        {:noreply, load(socket)}

      {:error, changeset} ->
        {:noreply, assign(socket, agent_error: errors(changeset))}
    end
  end

  defp load(%{assigns: %{account: account}} = socket) do
    assign(socket,
      archived: Agents.list_archived_agents(account.id),
      agents: Agents.list_agents(account.id),
      counts: Agents.subagent_counts(account.id),
      doors: entry_points(account.id)
    )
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
      <h1 class="text-xl font-bold text-gray-900 dark:text-white mb-1">Agents</h1>
      <p class="text-xs text-gray-500 mb-4">
        An agent is one app: its subagents see, launch and inspect only subagents and runs of the same agent.
        Workers and gards serve the whole account.
      </p>

      <%= if @agent_error do %>
        <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-3 text-xs">
          <%= @agent_error %>
          <%= if @force_id do %>
            <button phx-click="delete_agent" phx-value-id={@force_id} phx-value-force="true" class="ml-2 underline">Archive anyway</button>
          <% end %>
        </div>
      <% end %>

      <div class="border border-gray-200 dark:border-gray-800 rounded mb-3 overflow-x-auto">
        <table id="agents" class="w-full text-sm">
          <thead class="text-xs text-gray-500 text-left bg-gray-50 dark:bg-gray-900">
            <tr>
              <th class="px-4 py-2 font-normal">Agent</th>
              <th class="px-4 py-2 font-normal text-right whitespace-nowrap hidden sm:table-cell">Subagents</th>
              <th class="px-4 py-2 font-normal w-full hidden sm:table-cell">Entry points</th>
              <th class="px-3 sm:px-4 py-2"><span class="sr-only">Actions</span></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={agent <- @agents} id={"agent-#{agent.id}"} class="border-t border-gray-200 dark:border-gray-800 hover:bg-gray-50 dark:hover:bg-gray-900/50">
              <td class="px-4 py-2 align-top">
                <div class="whitespace-nowrap">
                  <.link navigate={"/agents/#{agent.slug}"} class="text-gray-900 dark:text-white hover:text-blue-600 dark:hover:text-blue-400"><%= agent.name %></.link>
                  <code class="ml-2 text-xs text-gray-500"><%= agent.slug %></code>
                  <span :if={Norns.Agents.Control.paused?(agent)} id={"paused-#{agent.id}"} class="ml-2 text-xs bg-yellow-100 dark:bg-yellow-900/40 text-yellow-800 dark:text-yellow-300 px-1.5 py-0.5 rounded">paused</span>
                </div>
                <%!-- Phones have no room for the count and entry point columns: show them under the name. --%>
                <div class="sm:hidden mt-1 text-xs text-gray-500"><% n = Map.get(@counts, agent.id, 0) %><%= n %> <%= if n == 1, do: "subagent", else: "subagents" %></div>
                <div class="sm:hidden mt-1.5"><.entry_chips doors={@doors[agent.id] || []} /></div>
              </td>
              <td class="px-4 py-2 text-right tabular-nums whitespace-nowrap align-top text-gray-700 dark:text-gray-300 hidden sm:table-cell">
                <%= Map.get(@counts, agent.id, 0) %>
              </td>
              <td class="px-4 py-2 align-top hidden sm:table-cell">
                <.entry_chips doors={@doors[agent.id] || []} />
              </td>
              <td class="px-3 sm:px-4 py-2 text-right whitespace-nowrap align-top">
                <button :if={agent.slug != "default"} phx-click="delete_agent" phx-value-id={agent.id}
                  data-confirm={"Archive #{agent.name} and its subagents? They leave the lists and stop taking runs. Their runs stay. Pushing its definition again brings it back."}
                  class="text-xs text-gray-400 hover:text-red-600">archive</button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <%= if @archived != [] do %>
        <button id="toggle-archived" phx-click="toggle_archived" class="text-xs underline decoration-dotted underline-offset-2 hover:decoration-solid text-gray-500 hover:text-gray-700 dark:hover:text-gray-300 mb-3">
          <%= if @show_archived, do: "hide archived", else: "show archived (#{length(@archived)})" %>
        </button>
        <%= if @show_archived do %>
          <div id="archived-agents" class="space-y-2 mb-3">
            <%= for agent <- @archived do %>
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1 border border-dashed border-gray-300 dark:border-gray-700 rounded px-4 py-2 opacity-70">
                <.link navigate={"/agents/#{agent.slug}"} class="text-sm text-gray-600 dark:text-gray-400 hover:text-blue-600 dark:hover:text-blue-400"><%= agent.name %></.link>
                <code class="text-xs text-gray-500"><%= agent.slug %></code>
                <span class="text-xs text-gray-500">archived <.local_time id={"archived-#{agent.id}"} at={agent.archived_at} /></span>
                <button phx-click="restore_agent" phx-value-id={agent.id}
                  class="ml-auto text-xs text-blue-600 hover:text-blue-700">restore</button>
              </div>
            <% end %>
          </div>
        <% end %>
      <% end %>

      <form phx-submit="create_agent" class="flex flex-col sm:flex-row sm:items-end gap-2 mb-10">
        <div>
          <label class="text-xs text-gray-500 block mb-1">New agent</label>
          <input type="text" name="name" required placeholder="GoodHype"
            class="w-full sm:w-auto bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Slug (optional)</label>
          <input type="text" name="slug" placeholder="goodhype"
            class="w-full sm:w-auto bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <button type="submit"
          class="self-start sm:self-auto text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Create agent</button>
      </form>

    <% end %>
    """
  end

  @max_chips 3

  # Entry-point names as chips: the first few, then "+N" with the rest in its title.
  attr :doors, :list, required: true

  defp entry_chips(%{doors: []} = assigns) do
    ~H"""
    <span class="text-xs text-gray-400 dark:text-gray-600">none</span>
    """
  end

  defp entry_chips(assigns) do
    {shown, rest} = Enum.split(assigns.doors, @max_chips)
    assigns = assign(assigns, shown: shown, rest: rest)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <code :for={name <- @shown} class="text-xs px-1.5 py-0.5 rounded bg-gray-100 dark:bg-gray-800 text-gray-700 dark:text-gray-300 whitespace-nowrap"><%= name %></code>
      <span :if={@rest != []} title={Enum.join(@rest, ", ")} class="text-xs px-1.5 py-0.5 text-gray-500 whitespace-nowrap cursor-help">+<%= length(@rest) %> more</span>
    </div>
    """
  end

  # Entry-point subagent names per agent id, for the list.
  defp entry_points(account_id) do
    subagents = Norns.Subagents.list_subagents(account_id)
    roles = subagents |> Norns.Subagents.Graph.for_subagents() |> Norns.Subagents.Graph.roles()

    subagents
    |> Enum.filter(&(roles[&1.id] == "entry_point"))
    |> Enum.group_by(& &1.agent_id, & &1.name)
    |> Map.new(fn {id, names} -> {id, Enum.sort(names)} end)
  end

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn
      # A limit on the account, not a field: its message stands alone.
      {:agents, v} -> Enum.join(List.wrap(v), ", ")
      {k, v} -> "#{k}: #{Enum.join(List.wrap(v), ", ")}"
    end)
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
