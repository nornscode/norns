defmodule NornsWeb.CredentialsLive do
  @moduledoc """
  The account's credentials (`Norns.Credentials`): add one, delete one, see
  which subagents name it and the latest calls through the gateway. Secrets
  are write-only here as in the API.
  """

  use NornsWeb, :live_view

  alias Norns.{Agents, Credentials}
  alias Norns.Credentials.Credential

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Credentials", form_error: nil, form_kind: "secret")

    case load_account(session) do
      {:ok, account} ->
        {:ok, socket |> assign(account: account, current_account: account) |> load()}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil)}
    end
  end

  @impl true
  def handle_event("create", params, socket) do
    hosts =
      (params["hosts"] || "")
      |> String.split([",", " ", "\n"], trim: true)

    kind = if params["kind"] == "github_app", do: "github_app", else: "secret"

    attrs = %{
      "account_id" => socket.assigns.account.id,
      "agent_id" => blank_to_nil(params["agent_id"]),
      "name" => String.trim(params["name"] || ""),
      "hosts" => if(kind == "github_app", do: [], else: hosts),
      "kind" => kind,
      "app_id" => blank_to_nil(params["app_id"])
    }

    case Credentials.create_credential(attrs, blank_to_nil(params["secret"])) do
      {:ok, _} -> {:noreply, socket |> assign(form_error: nil, form_kind: "secret") |> load()}
      {:error, changeset} -> {:noreply, assign(socket, form_error: errors(changeset))}
    end
  end

  def handle_event("kind", params, socket),
    do: {:noreply, assign(socket, form_kind: if(params["kind"] == "github_app", do: "github_app", else: "secret"))}

  def handle_event("delete", %{"id" => id}, socket) do
    case Credentials.get_credential(socket.assigns.account.id, id) do
      nil -> :ok
      credential -> Credentials.delete_credential(credential)
    end

    {:noreply, load(socket)}
  end

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  defp load(%{assigns: %{account: account}} = socket) do
    agents = Agents.list_agents(account.id)

    assign(socket,
      agents: agents,
      agent_names: Map.new(agents, &{&1.id, &1.slug}),
      credentials: Credentials.list_credentials(account.id),
      users: Credentials.users(account.id),
      uses: Credentials.recent_uses(account.id)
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
      <div class="flex flex-wrap items-center justify-between gap-3 mb-2">
        <h1 class="text-xl font-bold text-gray-900 dark:text-white">Credentials</h1>
        <button phx-click="refresh" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">refresh</button>
      </div>
      <p class="text-xs text-gray-500 mb-6 max-w-2xl">
        Secrets your tools use without seeing them. A tool call gets a short-lived stand-in and sends its
        request through <code class="text-gray-600 dark:text-gray-400">/gateway/&lt;host&gt;/…</code>;
        Norns swaps in the secret for the listed hosts only.
      </p>

      <div class="space-y-2 mb-8">
        <%= if @credentials == [] do %>
          <p class="text-xs text-gray-500">No credentials yet.</p>
        <% end %>
        <%= for c <- @credentials do %>
          <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-3">
            <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
              <span class="text-sm text-gray-900 dark:text-white font-medium"><%= c.name %></span>
              <span class="text-xs text-gray-500 border border-gray-300 dark:border-gray-700 rounded px-1.5"><%= kind_label(c) %></span>
              <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5">
                <%= if c.agent_id, do: @agent_names[c.agent_id] || "agent #{c.agent_id}", else: "every agent" %>
              </span>
              <span class="text-xs text-gray-500">last used <%= ago(c.last_used_at) %></span>
              <button phx-click="delete" phx-value-id={c.id}
                data-confirm={"Delete #{c.name}? Tools using it fail on their next request."}
                class="ml-auto text-xs text-red-600 hover:text-red-700">delete</button>
            </div>
            <div class="mt-1 text-xs text-gray-600 dark:text-gray-400 [overflow-wrap:anywhere]">
              hosts: <%= Enum.join(c.hosts, ", ") %>
            </div>
            <div class="mt-0.5 text-xs text-gray-500 [overflow-wrap:anywhere]">
              <% {ok, blocked} = Enum.split_with(@users[c.name] || [], fn {_, agent_id} -> Credentials.usable_by?(c, agent_id) end) %>
              <%= if ok == [] and blocked == [] do %>no subagent names it yet<% end %>
              <%= if ok != [] do %>used by <%= Enum.map_join(ok, ", ", &elem(&1, 0)) %><% end %>
              <%= if blocked != [] do %>
                <span class="text-orange-600 dark:text-orange-400">
                  <%= if ok != [], do: "· " %>named by <%= Enum.map_join(blocked, ", ", &elem(&1, 0)) %>, which belong to another Agent and get nothing
                </span>
              <% end %>
            </div>
          </div>
        <% end %>
      </div>

      <h2 class="text-sm font-semibold text-gray-900 dark:text-white mb-2">Recent calls</h2>
      <%= if @uses == [] do %>
        <p class="text-xs text-gray-500 mb-8">No calls through the gateway yet.</p>
      <% else %>
        <div class="overflow-x-auto mb-8">
          <table class="w-full text-xs">
            <thead>
              <tr class="text-left text-gray-500 border-b border-gray-200 dark:border-gray-800">
                <th class="py-1.5 pr-3 font-normal">when</th>
                <th class="py-1.5 pr-3 font-normal">credential</th>
                <th class="py-1.5 pr-3 font-normal">request</th>
                <th class="py-1.5 pr-3 font-normal">result</th>
                <th class="py-1.5 font-normal">run</th>
              </tr>
            </thead>
            <tbody>
              <%= for e <- @uses do %>
                <tr class="border-b border-gray-100 dark:border-gray-900 text-gray-700 dark:text-gray-300">
                  <td class="py-1.5 pr-3 whitespace-nowrap text-gray-500"><%= ago(e.inserted_at) %></td>
                  <td class="py-1.5 pr-3"><%= e.payload["credential"] %></td>
                  <td class="py-1.5 pr-3 [overflow-wrap:anywhere]"><%= e.payload["method"] %> <%= e.payload["host"] %><%= e.payload["path"] %></td>
                  <td class={"py-1.5 pr-3 whitespace-nowrap " <> result_class(e.payload)}><%= result(e.payload) %></td>
                  <td class="py-1.5"><a href={"/runs/#{e.run_id}"} class="text-blue-700 dark:text-blue-500 hover:underline">#<%= e.run_id %></a></td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>

      <form phx-submit="create" phx-change="kind" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 space-y-3 max-w-2xl">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Add a credential</h2>
        <div class="flex flex-wrap gap-3">
          <div>
            <label class="text-xs text-gray-500 block mb-1">Name</label>
            <input type="text" name="name" required placeholder="github"
              class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
          </div>
          <div>
            <label class="text-xs text-gray-500 block mb-1">Kind</label>
            <select name="kind"
              class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
              <option value="secret" selected={@form_kind == "secret"}>secret</option>
              <option value="github_app" selected={@form_kind == "github_app"}>GitHub App</option>
            </select>
          </div>
          <div>
            <label class="text-xs text-gray-500 block mb-1">Agent</label>
            <select name="agent_id"
              class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
              <option value="">every agent</option>
              <%= for agent <- @agents do %>
                <option value={agent.id}><%= agent.slug %></option>
              <% end %>
            </select>
          </div>
        </div>
        <%= if @form_kind == "github_app" do %>
          <div>
            <label class="text-xs text-gray-500 block mb-1">App ID</label>
            <input type="text" name="app_id" required inputmode="numeric" placeholder="123456"
              class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
          </div>
          <div>
            <label class="text-xs text-gray-500 block mb-1">Private key (the App's .pem file)</label>
            <textarea name="secret" required rows="4" autocomplete="off" spellcheck="false"
              placeholder="-----BEGIN RSA PRIVATE KEY-----"
              class="w-full font-mono text-xs bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-gray-900 dark:text-white"></textarea>
            <p class="text-xs text-gray-500 mt-1">
              Sent to api.github.com only. Norns mints a token per request, for the repositories in the
              tool's <code>repos</code> setting and no others.
            </p>
          </div>
        <% else %>
          <div>
            <label class="text-xs text-gray-500 block mb-1">Hosts it may be sent to</label>
            <input type="text" name="hosts" required placeholder="api.github.com, uploads.github.com"
              class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
          </div>
          <div>
            <label class="text-xs text-gray-500 block mb-1">Secret</label>
            <input type="password" name="secret" required autocomplete="off"
              class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
          </div>
        <% end %>
        <%= if @form_error do %>
          <p class="text-xs text-red-600"><%= @form_error %></p>
        <% end %>
        <button type="submit"
          class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Add credential</button>
      </form>
    <% end %>
    """
  end

  defp kind_label(%Credential{oauth_provider: p}) when is_binary(p), do: "#{p} sign-in, per person"
  defp kind_label(%Credential{kind: "github_app"}), do: "GitHub App"
  defp kind_label(%Credential{}), do: "secret"

  defp result(%{"denied" => reason}), do: "denied: " <> String.replace(reason, "_", " ")
  defp result(%{"status" => status}), do: to_string(status)
  defp result(_), do: ""

  defp result_class(%{"denied" => _}), do: "text-red-600 dark:text-red-400"
  defp result_class(%{"status" => s}) when is_integer(s) and s >= 400, do: "text-orange-600 dark:text-orange-400"
  defp result_class(_), do: "text-green-700 dark:text-green-400"

  defp ago(nil), do: "never"

  defp ago(%DateTime{} = at) do
    seconds = DateTime.diff(DateTime.utc_now(), at)

    cond do
      seconds < 60 -> "just now"
      seconds < 3600 -> "#{div(seconds, 60)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3600)}h ago"
      true -> "#{div(seconds, 86_400)}d ago"
    end
  end

  defp ago(%NaiveDateTime{} = at), do: ago(DateTime.from_naive!(at, "Etc/UTC"))

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: if(String.trim(value) == "", do: nil, else: value)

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
