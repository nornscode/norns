defmodule NornsWeb.WorkersLive do
  @moduledoc """
  Every worker holding a connection to this node for the current account.

  This is the liveness half of the deployment picture. A container can be
  "running" and still absent here — crash-looping, or unable to reach Norns.
  The list is read from `WorkerRegistry` on every refresh, so it is the same
  answer `GET /api/v2/workers` gives.
  """

  use NornsWeb, :live_view

  alias Norns.Workers.WorkerRegistry

  @refresh_ms 5_000

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Workers")

    case load_account(session) do
      {:ok, account} ->
        if connected?(socket), do: :timer.send_interval(@refresh_ms, :refresh)
        {:ok, assign(socket, account: account, current_account: account) |> load_workers()}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil, workers: [], asleep: [], agent_names: %{})}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, load_workers(socket)}
  end

  @impl true
  def handle_info(:refresh, socket) do
    {:noreply, load_workers(socket)}
  end

  defp load_workers(%{assigns: %{account: account}} = socket) do
    workers =
      account.id
      |> WorkerRegistry.connected_workers()
      |> Enum.sort_by(& &1.worker_id)

    # Declared serverless workers that are not connected. An awake one is
    # already in `workers` with its `serverless` badge; listing it twice
    # would suggest two of it.
    asleep =
      account.id
      |> WorkerRegistry.serverless_workers()
      |> Enum.reject(& &1.awake)
      |> Enum.sort_by(& &1.worker_id)

    agent_names = account.id |> Norns.Agents.list_all_agents() |> Map.new(&{&1.id, &1.slug})

    assign(socket, workers: workers, asleep: asleep, agent_names: agent_names)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @account == nil do %>
      <div class="mt-20 text-center text-gray-500">
        <p class="text-lg mb-2">Not authenticated</p>
        <p class="text-sm">Append <code class="text-gray-600 dark:text-gray-400">?token=your-api-key</code> to the URL</p>
      </div>
    <% else %>
      <div class="flex flex-wrap items-center justify-between gap-3 mb-6">
        <h1 class="text-xl font-bold text-gray-900 dark:text-white">Workers</h1>
        <button phx-click="refresh" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">refresh</button>
      </div>

      <%= if @workers == [] do %>
        <p class="text-xs text-gray-500 dark:text-gray-600 mb-8">
          No workers connected. A worker registers over the <code class="text-gray-600 dark:text-gray-400">/worker</code>
          socket and shows up here while its connection is open.
        </p>
      <% else %>
        <div class="space-y-2">
          <%= for worker <- @workers do %>
            <div id={"worker-#{worker.worker_id}"} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-3">
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                <span class={if worker.draining, do: "text-yellow-600", else: "text-green-600"}>●</span>
                <span class="text-sm text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= worker.worker_id %></span>
                <span class="text-xs text-gray-500"><%= if worker.draining, do: "draining", else: "ready" %></span>
                <%= for cap <- worker.capabilities do %>
                  <span class="text-xs px-1.5 py-0.5 rounded bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400"><%= cap %></span>
                <% end %>
                <%= if worker.serverless do %>
                  <span class="text-xs px-1.5 py-0.5 rounded bg-purple-100 dark:bg-purple-900/40 text-purple-700 dark:text-purple-400">serverless</span>
                <% end %>
                <%= if worker.gard do %>
                  <.link navigate="/gards" class="text-xs text-blue-700 dark:text-blue-500 hover:underline">gard <%= worker.gard %></.link>
                <% end %>
                <%= if worker.shared do %>
                  <span class="text-xs px-1.5 py-0.5 rounded bg-blue-50 dark:bg-blue-900/40 text-blue-700 dark:text-blue-300" title="Serves the Agents set to shared workers">shared</span>
                <% end %>
                <NornsWeb.AgentBadges.agent_badges agents={worker.agents} names={@agent_names} />
                <span class="text-xs text-gray-500 ml-auto">
                  connected <.local_time id={"worker-#{worker.worker_id}-at"} at={worker.connected_at} format="time" />
                </span>
              </div>

              <.tool_list worker={worker} />
            </div>
          <% end %>
        </div>
      <% end %>

      <%= if @asleep != [] do %>
        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mt-8 mb-2">Asleep</h2>
        <p class="text-xs text-gray-500 dark:text-gray-600 mb-3">
          Declared serverless workers with no connection right now. Their tools are still offered to agents;
          a call to one sends a wake.
        </p>
        <div class="space-y-2">
          <%= for worker <- @asleep do %>
            <div id={"asleep-#{worker.worker_id}"} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-3">
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                <span class="text-gray-400 dark:text-gray-600">●</span>
                <span class="text-sm text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= worker.worker_id %></span>
                <span class="text-xs text-gray-500">asleep</span>
                <%= for cap <- worker.capabilities do %>
                  <span class="text-xs px-1.5 py-0.5 rounded bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400"><%= cap %></span>
                <% end %>
                <span class="text-xs px-1.5 py-0.5 rounded bg-purple-100 dark:bg-purple-900/40 text-purple-700 dark:text-purple-400">serverless</span>
                <NornsWeb.AgentBadges.agent_badges agents={worker.agents} names={@agent_names} />
                <span class="text-xs text-gray-500 ml-auto">
                  <%= if worker.last_woken_at do %>
                    last woken <.local_time id={"asleep-#{worker.worker_id}-at"} at={worker.last_woken_at} format="time" />
                  <% else %>
                    never woken
                  <% end %>
                </span>
              </div>

              <.tool_list worker={worker} />
            </div>
          <% end %>
        </div>
      <% end %>
    <% end %>
    """
  end

  attr :worker, :map, required: true

  defp tool_list(assigns) do
    ~H"""
    <div class="mt-2 text-xs text-gray-600 dark:text-gray-400 sm:pl-6 [overflow-wrap:anywhere]">
      <%= if @worker.tools == [] do %>
        no tools
      <% else %>
        <%= @worker.tool_count %> <%= if @worker.tool_count == 1, do: "tool", else: "tools" %>:
        <%= Enum.join(@worker.tools, ", ") %>
      <% end %>
    </div>
    """
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
