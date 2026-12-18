defmodule NornsWeb.KeysLive do
  @moduledoc """
  The account's API keys: mint a key over all agents or some, revoke any
  key. A new key's token is shown once, here.
  """

  use NornsWeb, :live_view

  alias Norns.{Agents, Accounts}
  alias Norns.Accounts.ApiKey

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Keys")

    case load_account(session) do
      {:ok, account} ->
        {:ok,
         socket
         |> assign(account: account, current_account: account, new_token: nil, key_error: nil)
         |> load()}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil, agents: [], keys: [])}
    end
  end

  @impl true
  def handle_event("create_key", params, socket) do
    agents =
      case params["access"] do
        "some" -> Map.get(params, "agent_ids", [])
        _ -> "all"
      end

    attrs = %{name: String.trim(params["name"] || ""), scope: %{"kind" => "api", "agents" => agents}}

    case Accounts.create_api_key(socket.assigns.account.id, attrs) do
      {:ok, key} ->
        {:noreply, socket |> assign(new_token: %{name: key.name, token: key.token}, key_error: nil) |> load()}

      {:error, changeset} ->
        {:noreply, assign(socket, key_error: errors(changeset))}
    end
  end

  def handle_event("revoke_key", %{"name" => name}, socket) do
    Accounts.revoke_api_key(socket.assigns.account.id, name)
    {:noreply, socket |> assign(new_token: nil) |> load()}
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, new_token: nil)}
  end

  defp load(%{assigns: %{account: account}} = socket) do
    assign(socket,
      agents: Agents.list_agents(account.id),
      keys: Accounts.list_api_keys(account.id)
    )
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
      <h1 class="text-xl font-bold text-gray-900 dark:text-white mb-1">API keys</h1>
      <p class="text-xs text-gray-500 mb-4">
        A key over all agents has the account's full power. A key over some agents reaches only their subagents,
        runs, conversations, triggers, hooks and run webhooks, and cannot manage keys, agents, gards or workers.
      </p>

      <%= if @new_token do %>
        <div class="bg-green-50 dark:bg-green-900/30 border border-green-300 dark:border-green-800 rounded px-4 py-3 mb-4">
          <p class="text-xs text-green-800 dark:text-green-300 mb-1">
            Key <strong><%= @new_token.name %></strong> created. Copy the token now; it is not shown again.
          </p>
          <code id="new-token" class="block text-sm text-gray-900 dark:text-white select-all break-all"><%= @new_token.token %></code>
          <button phx-click="dismiss_token" class="mt-2 text-xs text-gray-500 hover:text-gray-700">done</button>
        </div>
      <% end %>

      <%= if @key_error do %>
        <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-3 text-xs">
          <%= @key_error %>
        </div>
      <% end %>

      <div class="space-y-2 mb-3">
        <%= if @keys == [] do %>
          <p class="text-xs text-gray-500">No keys yet.</p>
        <% end %>
        <%= for key <- @keys do %>
          <div class="flex flex-wrap items-center gap-x-3 gap-y-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2">
            <span class="text-sm text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= key.name %></span>
            <span class="text-xs text-gray-500"><%= describe(key, @agents) %></span>
            <span class="text-xs text-gray-400"><%= Calendar.strftime(key.inserted_at, "%Y-%m-%d") %></span>
            <button phx-click="revoke_key" phx-value-name={key.name}
              data-confirm={"Revoke #{key.name}? Anything using it stops working immediately."}
              class="ml-auto text-xs text-red-600 hover:text-red-700">revoke</button>
          </div>
        <% end %>
      </div>

      <form phx-submit="create_key" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 space-y-3">
        <div>
          <label class="text-xs text-gray-500 block mb-1">New key name</label>
          <input type="text" name="name" required placeholder="goodhype-prod"
            class="w-full sm:w-auto bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div class="text-sm text-gray-900 dark:text-white space-y-1">
          <label class="flex items-center gap-2">
            <input type="radio" name="access" value="all" checked /> All agents (full power)
          </label>
          <label class="flex items-center gap-2">
            <input type="radio" name="access" value="some" /> Only these agents:
          </label>
          <div class="pl-6 flex flex-wrap gap-3">
            <%= for agent <- @agents do %>
              <label class="flex items-center gap-1 text-xs">
                <input type="checkbox" name="agent_ids[]" value={agent.id} /> <%= agent.slug %>
              </label>
            <% end %>
          </div>
        </div>
        <button type="submit"
          class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Mint key</button>
      </form>
    <% end %>
    """
  end

  defp describe(%ApiKey{scope: %{"kind" => "worker", "gard_id" => gard_id}}, _agents), do: "worker · gard ##{gard_id}"

  defp describe(%ApiKey{scope: %{"agents" => "created"}}, _agents), do: "creator · agents it makes"

  defp describe(%ApiKey{} = key, agents) do
    case ApiKey.agents(key) do
      :all ->
        "all agents"

      ids ->
        slugs = for id <- ids, agent = Enum.find(agents, &(&1.id == id)), do: agent.slug
        "agents: " <> Enum.join(slugs, ", ")
    end
  end

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn {k, v} -> "#{k}: #{Enum.join(List.wrap(v), ", ")}" end)
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
