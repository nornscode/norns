defmodule NornsWeb.ToolsLive do
  @moduledoc """
  The account's tools. `/tools` lists the packs: for each, its tools, the
  workers serving them (and whether they are connected), 7-day calls and
  success, and the subagents offered any of it; then the built-ins and the
  health table. `/tools/packs/:pack` lists one pack's tools, one line each
  (click a row for the whole description). `?agent_id=` narrows both to one
  agent's tools. Tools no worker put in a pack are under `_none`.
  """

  use NornsWeb, :live_view

  alias Norns.Tools.{Builtins, Catalog}
  alias Phoenix.LiveView.JS

  @no_pack "_none"

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Tools")

    case load_account(session) do
      {:ok, account} ->
        {:ok,
         assign(socket,
           account: account,
           current_account: account,
           agents: Norns.Agents.list_agents(account.id),
           agent_id: nil,
           built_in: Builtins.all(),
           packs: [],
           pack: nil,
           tools: [],
           health: []
         )}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil, built_in: [], packs: [], pack: nil, tools: [], health: [])}
    end
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{account: nil}} = socket), do: {:noreply, socket}

  def handle_params(params, _uri, socket) do
    account_id = socket.assigns.account.id
    agent_id = parse_agent(params["agent_id"], socket.assigns.agents)
    scope = if agent_id, do: [agent_id], else: :all
    entries = Catalog.entries(account_id, agent_id: agent_id)

    socket = assign(socket, agent_id: agent_id)

    case socket.assigns.live_action do
      :pack ->
        pack = if params["pack"] == @no_pack, do: nil, else: params["pack"]

        {:noreply,
         assign(socket,
           pack: pack,
           tools: Enum.filter(entries, &(&1.pack == pack)),
           page_title: "Tools · #{pack || "no pack"}"
         )}

      _ ->
        packs =
          entries
          |> Enum.chunk_by(& &1.pack)
          |> Enum.map(&pack_summary/1)

        {:noreply,
         assign(socket, packs: packs, page_title: "Tools", health: Norns.Tools.Health.summary(account_id, agents: scope))}
    end
  end

  @impl true
  def handle_event("filter", %{"agent_id" => agent_id}, socket) do
    agent_id = if agent_id in [nil, ""], do: nil, else: agent_id
    base = if socket.assigns.live_action == :pack, do: pack_path(socket.assigns.pack, nil), else: "/tools"
    {:noreply, push_patch(socket, to: with_agent(base, agent_id))}
  end

  defp pack_summary([first | _] = tools) do
    workers = tools |> Enum.flat_map(& &1.workers) |> Enum.uniq_by(& &1.worker_id) |> Enum.sort_by(&{status_rank(&1.status), &1.worker_id})
    rows = tools |> Enum.map(& &1.health) |> Enum.reject(&is_nil/1)
    calls = rows |> Enum.map(& &1.calls) |> Enum.sum()
    failures = rows |> Enum.map(& &1.failures) |> Enum.sum()

    %{
      pack: first.pack,
      count: length(tools),
      workers: workers,
      calls: calls,
      success_rate: if(calls > 0, do: (calls - failures) / calls),
      offered_to: tools |> Enum.flat_map(& &1.offered_to) |> Enum.uniq() |> Enum.sort(),
      conflicts: Enum.count(tools, & &1.conflict?)
    }
  end

  defp status_rank(:live), do: 0
  defp status_rank(:asleep), do: 1
  defp status_rank(_), do: 2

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
        <h1 class="text-xl font-bold text-gray-900 dark:text-white">
          <%= if @live_action == :pack do %>
            <.link patch={with_agent("/tools", @agent_id)} class="text-gray-500 hover:text-gray-900 dark:hover:text-white">Tools</.link>
            <span class="text-gray-400">/</span> <%= @pack || "no pack" %>
          <% else %>
            Tools
          <% end %>
        </h1>
        <form :if={length(@agents) > 1} id="tools-filter" phx-change="filter" class="text-sm">
          <select name="agent_id" class="bg-white dark:bg-gray-900 border border-gray-300 dark:border-gray-700 rounded px-2 py-1">
            <option value="">all agents</option>
            <option :for={a <- @agents} value={a.id} selected={a.id == @agent_id}><%= a.name %></option>
          </select>
        </form>
      </div>

      <%= if @live_action == :pack do %>
        <.pack_tools tools={@tools} />
      <% else %>
        <.pack_list packs={@packs} agent_id={@agent_id} />

        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Built-in</h2>
        <div class="text-xs text-gray-500 mb-8 space-y-0.5">
          <div :for={tool <- @built_in} class="truncate" title={tool.description}><span class="text-gray-900 dark:text-white"><%= tool.name %></span> · <%= tool.description %></div>
        </div>

      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Health <span class="font-normal text-gray-500">(last 7 days)</span></h2>
        <%= if @health == [] do %>
          <p class="text-xs text-gray-500 dark:text-gray-600 mb-8">No tool calls yet.</p>
        <% else %>
          <div class="overflow-x-auto mb-8">
            <table id="tool-health" class="w-full text-xs text-left whitespace-nowrap">
              <thead class="text-gray-500 border-b border-gray-200 dark:border-gray-800">
                <tr>
                  <th class="py-1 pr-4">Tool</th>
                  <th class="py-1 pr-4 text-right">Calls</th>
                  <th class="py-1 pr-4 text-right">Success</th>
                  <th class="py-1 pr-4 text-right">Errors</th>
                  <th class="py-1 pr-4 text-right">Timeouts</th>
                  <th class="py-1 pr-4 text-right">Avg ms</th>
                  <th class="py-1 pr-4 text-right">Max ms</th>
                  <th class="py-1 pr-4 text-right">Avg size</th>
                  <th class="py-1 pr-4 text-right">Max size</th>
                  <th class="py-1 pr-4 text-right" title="Estimated tokens added to context, all calls">Tokens</th>
                  <th class="py-1 text-right" title="Average share of the context window one result takes">Ctx share</th>
                </tr>
              </thead>
              <tbody class="text-gray-900 dark:text-white">
                <%= for row <- @health do %>
                  <tr class="border-b border-gray-100 dark:border-gray-900">
                    <td class="py-1 pr-4"><%= row.name %></td>
                    <td class="py-1 pr-4 text-right"><%= row.calls %></td>
                    <td class={"py-1 pr-4 text-right #{success_class(row.success_rate)}"}><%= percent(row.success_rate) %></td>
                    <td class="py-1 pr-4 text-right"><%= row.errors %></td>
                    <td class="py-1 pr-4 text-right"><%= row.timeouts %></td>
                    <td class="py-1 pr-4 text-right"><%= row.avg_ms || "–" %></td>
                    <td class="py-1 pr-4 text-right"><%= row.max_ms || "–" %></td>
                    <td class="py-1 pr-4 text-right"><%= bytes(row.avg_bytes) %></td>
                    <td class="py-1 pr-4 text-right"><%= bytes(row.max_bytes) %></td>
                    <td class="py-1 pr-4 text-right"><%= row.total_tokens %></td>
                    <td class="py-1 text-right"><%= percent(row.avg_context_share) %></td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      <% end %>
    <% end %>
    """
  end

  defp pack_list(assigns) do
    ~H"""
    <%= if @packs == [] do %>
      <p class="text-xs text-gray-500 dark:text-gray-600 mb-8">No worker has registered tools yet.</p>
    <% else %>
      <div class="overflow-x-auto mb-8">
        <table id="packs" class="w-full min-w-[44rem] text-sm text-left">
          <thead class="text-xs text-gray-500 border-b border-gray-200 dark:border-gray-800">
            <tr>
              <th class="py-1 pr-4 font-normal">Pack</th>
              <th class="py-1 pr-4 font-normal text-right">Tools</th>
              <th class="py-1 pr-4 font-normal">Served by</th>
              <th class="py-1 pr-4 font-normal text-right" title="Last 7 days">Calls</th>
              <th class="py-1 pr-4 font-normal text-right">Success</th>
              <th class="py-1 font-normal">Offered to</th>
            </tr>
          </thead>
          <tbody class="text-gray-900 dark:text-white">
            <tr :for={p <- @packs} id={"pack-#{p.pack || "none"}"} class="border-b border-gray-100 dark:border-gray-900 hover:bg-gray-50 dark:hover:bg-gray-900">
              <td class="py-2 pr-4 whitespace-nowrap">
                <.link navigate={with_agent(pack_path(p.pack, nil), @agent_id)} class="font-medium hover:underline"><%= p.pack || "no pack" %></.link>
                <span :if={p.conflicts > 0} class="ml-1 text-xs px-1 rounded bg-yellow-100 dark:bg-yellow-900/40 text-yellow-800 dark:text-yellow-400" title="Tools whose workers advertise different definitions">definitions differ</span>
              </td>
              <td class="py-2 pr-4 text-right"><%= p.count %></td>
              <td class="py-2 pr-4 whitespace-nowrap"><.workers workers={p.workers} /></td>
              <td class="py-2 pr-4 text-right"><%= if p.calls > 0, do: p.calls, else: "–" %></td>
              <td class={"py-2 pr-4 text-right #{success_class(p.success_rate)}"}><%= percent(p.success_rate) %></td>
              <td class="py-2 text-gray-600 dark:text-gray-400 max-w-[16rem] truncate" title={Enum.join(p.offered_to, ", ")}><%= offered(p.offered_to) %></td>
            </tr>
          </tbody>
        </table>
      </div>
    <% end %>
    """
  end

  defp pack_tools(assigns) do
    ~H"""
    <%= if @tools == [] do %>
      <p class="text-xs text-gray-500 dark:text-gray-600">No tools in this pack.</p>
    <% else %>
      <p class="text-xs text-gray-500 mb-3">Click a tool to read its whole description.</p>
      <div class="overflow-x-auto">
        <table class="w-full min-w-[48rem] table-fixed text-xs text-left">
          <thead class="text-gray-500 border-b border-gray-200 dark:border-gray-800">
            <tr>
              <th class="py-1 pr-4 font-normal">Tool</th>
              <th class="py-1 pr-4 font-normal w-48">Served by</th>
              <th class="py-1 pr-4 font-normal text-right w-14" title="Last 7 days">Calls</th>
              <th class="py-1 pr-4 font-normal text-right w-16">Success</th>
              <th class="py-1 pr-4 font-normal text-right w-16">Avg ms</th>
              <th class="py-1 font-normal w-32">Offered to</th>
            </tr>
          </thead>
          <tbody class="text-gray-900 dark:text-white">
            <tr :for={tool <- @tools} id={"tool-#{tool.name}"} class="border-b border-gray-100 dark:border-gray-900 align-top cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-900"
                phx-click={JS.toggle_class("truncate whitespace-normal", to: "#desc-#{tool.name}")}>
              <td class="py-1.5 pr-4">
                <span class="font-medium"><%= tool.name %></span>
                <span :if={tool.conflict?} class="ml-1 px-1 rounded bg-yellow-100 dark:bg-yellow-900/40 text-yellow-800 dark:text-yellow-400" title="Workers serving this name advertise different definitions">definitions differ</span>
                <span id={"desc-#{tool.name}"} class="block text-gray-500 truncate"><%= tool.description %></span>
              </td>
              <td class="py-1.5 pr-4 truncate">
                <div :for={w <- tool.workers} class="truncate" title={worker_title(w)}>
                  <span class={"inline-block w-1.5 h-1.5 rounded-full mr-1 align-middle #{status_dot(w.status)}"}></span><%= w.worker_id %><span :if={w.status != :live} class="text-gray-500"> · <%= status_label(w) %></span>
                </div>
              </td>
              <td class="py-1.5 pr-4 text-right"><%= (tool.health && tool.health.calls) || "–" %></td>
              <td class={"py-1.5 pr-4 text-right #{success_class(tool.health && tool.health.success_rate)}"}><%= percent(tool.health && tool.health.success_rate) %></td>
              <td class="py-1.5 pr-4 text-right"><%= (tool.health && tool.health.avg_ms) || "–" %></td>
              <td class="py-1.5 text-gray-600 dark:text-gray-400 truncate" title={Enum.join(tool.offered_to, ", ")}><%= offered(tool.offered_to) %></td>
            </tr>
          </tbody>
        </table>
      </div>
    <% end %>
    """
  end

  defp workers(assigns) do
    ~H"""
    <span :for={{w, i} <- Enum.with_index(@workers)} title={worker_title(w)}><span :if={i > 0} class="text-gray-400">, </span><span class={"inline-block w-1.5 h-1.5 rounded-full mr-1 align-middle #{status_dot(w.status)}"}></span><%= w.worker_id %></span>
    """
  end

  defp pack_path(nil, _), do: "/tools/packs/#{@no_pack}"
  defp pack_path(pack, _), do: "/tools/packs/#{pack}"

  defp with_agent(path, nil), do: path
  defp with_agent(path, agent_id), do: path <> "?" <> URI.encode_query(%{"agent_id" => agent_id})


  defp status_dot(:live), do: "bg-green-500"
  defp status_dot(:asleep), do: "bg-gray-400"
  defp status_dot(:gone), do: "bg-red-500"

  defp status_label(%{status: :asleep}), do: "asleep"
  defp status_label(%{status: :gone, last_seen_at: nil}), do: "gone"
  defp status_label(%{status: :gone, last_seen_at: at}), do: "gone, last seen #{ago(at)}"

  defp worker_title(%{gard_id: nil} = w), do: "#{w.worker_id}: #{w.status}"
  defp worker_title(w), do: "#{w.worker_id} (gard #{w.gard_id}): #{w.status}"

  defp ago(at) do
    seconds = DateTime.diff(DateTime.utc_now(), at)

    cond do
      seconds < 3600 -> "#{max(div(seconds, 60), 1)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3600)}h ago"
      true -> "#{div(seconds, 86_400)}d ago"
    end
  end

  defp offered([]), do: "none"
  defp offered([a]), do: a
  defp offered([a, b]), do: "#{a}, #{b}"
  defp offered([a, b | rest]), do: "#{a}, #{b} +#{length(rest)}"

  defp parse_agent(value, agents) do
    with {id, ""} <- Integer.parse(to_string(value || "")),
         true <- Enum.any?(agents, &(&1.id == id)) do
      id
    else
      _ -> nil
    end
  end

  defp percent(nil), do: "–"
  defp percent(rate), do: "#{Float.round(rate * 100, 1)}%"

  defp success_class(nil), do: ""
  defp success_class(rate) when rate >= 0.99, do: "text-green-700 dark:text-green-500"
  defp success_class(rate) when rate >= 0.9, do: "text-yellow-700 dark:text-yellow-500"
  defp success_class(_), do: "text-red-700 dark:text-red-500"

  defp bytes(nil), do: "–"
  defp bytes(n) when n < 1024, do: "#{n} B"
  defp bytes(n) when n < 1_048_576, do: "#{Float.round(n / 1024, 1)} KB"
  defp bytes(n), do: "#{Float.round(n / 1_048_576, 1)} MB"

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
