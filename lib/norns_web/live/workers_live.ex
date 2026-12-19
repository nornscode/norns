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

        {:ok,
         assign(socket, account: account, current_account: account, open: MapSet.new())
         |> load_workers()}

      :error ->
        {:ok,
         assign(socket,
           account: nil,
           current_account: nil,
           workers: [],
           asleep: [],
           agent_names: %{},
           open: MapSet.new()
         )}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, load_workers(socket)}
  end

  # Opens or closes one worker's pack, showing its tools under the pack list.
  def handle_event("toggle_pack", %{"worker" => worker, "pack" => pack}, socket) do
    key = {worker, pack}
    open = socket.assigns.open
    open = if MapSet.member?(open, key), do: MapSet.delete(open, key), else: MapSet.put(open, key)
    {:noreply, assign(socket, open: open)}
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
        <h1 class="page-title">Workers</h1>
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
                <span class="font-mono text-[13px] font-medium text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= worker.worker_id %></span>
                <span class="text-xs text-gray-500"><%= if worker.draining, do: "draining", else: "ready" %></span>
                <%= for cap <- worker.capabilities do %>
                  <span class="font-mono text-[11px] px-1.5 py-0.5 rounded bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400"><%= cap %></span>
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

              <.tool_list worker={worker} open={@open} />
            </div>
          <% end %>
        </div>
      <% end %>

      <%= if @asleep != [] do %>
        <h2 class="section-title mt-8">Asleep</h2>
        <p class="text-xs text-gray-500 dark:text-gray-600 mb-3">
          Declared serverless workers with no connection right now. Their tools are still offered to agents;
          a call to one sends a wake.
        </p>
        <div class="space-y-2">
          <%= for worker <- @asleep do %>
            <div id={"asleep-#{worker.worker_id}"} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-3">
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                <span class="text-gray-400 dark:text-gray-600">●</span>
                <span class="font-mono text-[13px] font-medium text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= worker.worker_id %></span>
                <span class="text-xs text-gray-500">asleep</span>
                <%= for cap <- worker.capabilities do %>
                  <span class="font-mono text-[11px] px-1.5 py-0.5 rounded bg-gray-200 dark:bg-gray-800 text-gray-600 dark:text-gray-400"><%= cap %></span>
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

              <.tool_list worker={worker} open={@open} />
            </div>
          <% end %>
        </div>
      <% end %>
    <% end %>
    """
  end

  attr(:worker, :map, required: true)
  attr(:open, :any, required: true)

  # The worker's tools as a row of packs with counts. Clicking a pack opens
  # its tool names (each linking to the tool's page) below the row.
  defp tool_list(assigns) do
    ~H"""
    <div class="mt-2 text-xs text-gray-600 dark:text-gray-400 sm:pl-6">
      <%= if @worker.tools == [] do %>
        no tools
      <% else %>
        <div class="flex flex-wrap items-center gap-1.5">
          <span class="mr-1">
            <%= @worker.tool_count %> <%= if @worker.tool_count == 1, do: "tool", else: "tools" %><%= if named_packs(@worker.packs) > 0 do %>
              in <%= named_packs(@worker.packs) %> <%= if named_packs(@worker.packs) == 1, do: "pack", else: "packs" %><% end %>
          </span>
          <button
            :for={p <- @worker.packs}
            type="button"
            id={"pack-#{@worker.worker_id}-#{pack_key(p.pack)}"}
            phx-click="toggle_pack"
            phx-value-worker={@worker.worker_id}
            phx-value-pack={pack_key(p.pack)}
            aria-expanded={to_string(open?(@open, @worker, p))}
            class={[
              "font-mono px-1.5 py-0.5 rounded border no-underline",
              if(open?(@open, @worker, p),
                do: "border-gray-400 dark:border-gray-500 bg-gray-200 dark:bg-gray-800 text-gray-900 dark:text-white",
                else: "border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-950 hover:border-gray-400 dark:hover:border-gray-600"
              )
            ]}
          >
            <span class={if p.pack == nil, do: "italic"}><%= p.pack || "no pack" %></span>
            <span class="text-gray-500 ml-0.5"><%= length(p.tools) %></span>
          </button>
        </div>
        <div :for={p <- @worker.packs} :if={open?(@open, @worker, p)} class="mt-2 font-mono [overflow-wrap:anywhere]">
          <.link navigate={pack_path(p.pack)} class="text-gray-900 dark:text-white hover:underline"><%= p.pack || "no pack" %></.link>:
          <%= for {tool, i} <- Enum.with_index(p.tools) do %><span :if={i > 0}>, </span><.link navigate={tool_path(tool)} class="hover:underline"><%= tool %></.link><% end %>
        </div>
      <% end %>
    </div>
    """
  end

  # Matches ToolsLive's `/tools/packs/_none` for tools in no pack.
  @no_pack "_none"

  defp pack_key(nil), do: @no_pack
  defp pack_key(pack), do: pack

  defp named_packs(packs), do: Enum.count(packs, &(&1.pack != nil))

  defp open?(open, worker, %{pack: pack}),
    do: MapSet.member?(open, {worker.worker_id, pack_key(pack)})

  defp pack_path(pack), do: "/tools/packs/#{URI.encode(pack_key(pack), &URI.char_unreserved?/1)}"
  defp tool_path(name), do: "/tools/#{URI.encode(name, &URI.char_unreserved?/1)}"

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
