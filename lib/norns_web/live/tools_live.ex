defmodule NornsWeb.ToolsLive do
  use NornsWeb, :live_view

  alias Norns.Tools.Catalog

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Tools")

    case load_account(session) do
      {:ok, account} ->
        # Via the catalog so the page shows the deduplicated list subagents are
        # actually offered, not a union that includes shadowed entries.
        {worker_tools, built_in} =
          account.id
          |> Catalog.for_account()
          |> Enum.split_with(&(Catalog.source(&1) == "worker"))

        {:ok,
         assign(socket,
           account: account,
           current_account: account,
           built_in: built_in,
           worker_tools: worker_tools,
           health: Norns.Tools.Health.summary(account.id)
         )}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil, built_in: [], worker_tools: [], health: [])}
    end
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
      <h1 class="text-xl font-bold text-gray-900 dark:text-white mb-6">Tools</h1>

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

      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Built-in</h2>
      <div class="space-y-1 mb-8">
        <%= for tool <- @built_in do %>
          <div class="flex items-start sm:items-center justify-between gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2">
            <div class="min-w-0">
              <span class="text-sm text-gray-900 dark:text-white"><%= tool.name %></span>
              <span class="block sm:inline text-xs text-gray-500 mt-0.5 sm:mt-0 sm:ml-3"><%= tool.description %></span>
            </div>
            <span class={"shrink-0 text-xs #{if tool.source == :builtin, do: "text-yellow-700 dark:text-yellow-600", else: "text-green-700 dark:text-green-600"}"}>
              <%= if tool.source == :builtin, do: "builtin", else: "local" %>
            </span>
          </div>
        <% end %>
      </div>

      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Worker Tools</h2>
      <%= if @worker_tools == [] do %>
        <p class="text-xs text-gray-500 dark:text-gray-600">No workers connected.</p>
      <% else %>
        <div class="space-y-1">
          <%= for tool <- @worker_tools do %>
            <div class="flex items-start sm:items-center justify-between gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2">
              <div class="min-w-0">
                <span class="text-sm text-gray-900 dark:text-white"><%= tool.name %></span>
                <span class="block sm:inline text-xs text-gray-500 mt-0.5 sm:mt-0 sm:ml-3"><%= tool.description %></span>
              </div>
              <span class="shrink-0 text-xs text-blue-700 dark:text-blue-600">remote</span>
            </div>
          <% end %>
        </div>
      <% end %>
    <% end %>
    """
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
