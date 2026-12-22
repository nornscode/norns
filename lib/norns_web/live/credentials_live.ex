defmodule NornsWeb.CredentialsLive do
  @moduledoc """
  The account's credentials (`Norns.Credentials`): add one, delete one, see
  which subagents name it and the latest calls through the gateway; and the
  personal sign-ins (OAuth apps and who has signed in, with revoke). Secrets
  are write-only here as in the API.
  """

  use NornsWeb, :live_view

  alias Norns.{Agents, Credentials}
  alias Norns.Credentials.Credential
  import NornsWeb.BrandLogos, only: [logo: 1]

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
      "agent_id" => if(params["agent_id"] != "all", do: blank_to_nil(params["agent_id"])),
      "every_agent" => params["agent_id"] == "all",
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

  def handle_event("share", %{"credential" => id} = params, socket) do
    known = MapSet.new(socket.assigns.agents, &to_string(&1.id))
    ids = params["agents"] |> List.wrap() |> Enum.filter(&(&1 in known))

    with %Credential{} = credential <- Credentials.get_credential(socket.assigns.account.id, id),
         {:ok, _} <- Credentials.update_credential(credential, %{"shared_with" => ids, "every_agent" => params["every"] == "true"}) do
      {:noreply, socket |> put_flash(:info, "Saved") |> load()}
    else
      nil -> {:noreply, load(socket)}
      {:error, changeset} -> {:noreply, put_flash(socket, :error, errors(changeset))}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    case Credentials.get_credential(socket.assigns.account.id, id) do
      nil -> :ok
      credential -> Credentials.delete_credential(credential)
    end

    {:noreply, load(socket)}
  end

  def handle_event("revoke_grant", %{"id" => id}, socket) do
    case Norns.OAuth.get_grant(socket.assigns.account.id, id) do
      nil -> {:noreply, socket}
      grant ->
        {:ok, _} = Norns.OAuth.revoke_grant(grant)
        {:noreply, socket |> put_flash(:info, "Sign-in revoked") |> load()}
    end
  end

  def handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  defp load(%{assigns: %{account: account}} = socket) do
    agents = Agents.list_agents(account.id)

    assign(socket,
      agents: agents,
      agent_names: Map.new(agents, &{&1.id, &1.slug}),
      credentials: Credentials.list_credentials(account.id),
      users: Credentials.users(account.id),
      uses: Credentials.recent_uses(account.id),
      oauth_providers: Norns.OAuth.list_providers(account.id),
      oauth_grants: Norns.OAuth.list_grants(account.id),
      oauth_redirect: Norns.OAuth.redirect_uri()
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
        <h1 class="page-title">Credentials</h1>
        <button phx-click="refresh" class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">refresh</button>
      </div>
      <p class="text-xs text-gray-500 mb-1">API keys and sign-ins your tools use.</p>
      <p class="text-xs text-gray-500 mb-6">Tools never see them. Norns adds them to requests, only for the hosts you list.</p>

      <div class="space-y-2 mb-8">
        <%= if @credentials == [] do %>
          <p class="text-xs text-gray-500">No credentials yet.</p>
        <% end %>
        <%= for c <- @credentials do %>
          <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-3">
            <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
              <.logo name={c.oauth_provider || c.name} />
              <span class="font-mono text-sm text-gray-900 dark:text-white font-medium"><%= c.name %></span>
              <span class="text-xs text-gray-500 border border-gray-300 dark:border-gray-700 rounded px-1.5"><%= kind_label(c) %></span>
              <span class="text-xs text-purple-700 dark:text-purple-400 border border-purple-200 dark:border-purple-900 rounded px-1.5">
                <%= shared_label(c, @agent_names) %>
              </span>
              <span :if={c.person} class="font-mono text-xs text-gray-500 border border-gray-300 dark:border-gray-700 rounded px-1.5">
                only for <%= c.person %>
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
                  <%= if ok != [], do: "· " %>blocked for <%= Enum.map_join(blocked, ", ", &elem(&1, 0)) %> (not shared with <%= blocked |> Enum.map(&(@agent_names[elem(&1, 1)] || "its Agent")) |> Enum.uniq() |> Enum.join(", ") %>)
                </span>
              <% end %>
            </div>
            <details id={"share-#{c.id}"} class="mt-1 text-xs text-gray-500">
              <summary class="cursor-pointer hover:text-gray-700 dark:hover:text-gray-300 w-fit">Share</summary>
              <form id={"share-form-#{c.id}"} phx-submit="share" class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-2">
                <input type="hidden" name="credential" value={c.id} />
                <label :for={agent <- @agents} :if={agent.id != c.agent_id} class="inline-flex items-center gap-1.5">
                  <input type="checkbox" name="agents[]" value={agent.id} checked={agent.id in c.shared_with} /><%= agent.slug %>
                </label>
                <label :if={is_nil(c.person)} class="inline-flex items-center gap-1.5">
                  <input type="checkbox" name="every" value="true" checked={c.every_agent} />every agent, new ones too
                </label>
                <button type="submit" class="text-xs border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-gray-700 dark:text-gray-300">Save</button>
              </form>
            </details>
          </div>
        <% end %>
      </div>

      <h2 class="section-title !mb-1">Personal sign-ins</h2>
      <p class="text-xs text-gray-500 mb-1">Each person signs in with their own account.</p>
      <p class="text-xs text-gray-500 mb-3">Agents use only that person's sign-in.</p>
      <details class="mb-3 text-xs text-gray-500">
        <summary class="cursor-pointer hover:text-gray-700 dark:hover:text-gray-300 w-fit">Set up an app</summary>
        <div class="mt-2 space-y-1 pl-3 border-l border-gray-200 dark:border-gray-800">
          <p>Redirect URI: <span class="font-mono text-gray-700 dark:text-gray-300 select-all"><%= @oauth_redirect %></span></p>
          <p>Add it with <span class="font-mono">POST /api/v2/oauth/providers</span>.</p>
        </div>
      </details>
      <%= if @oauth_providers == [] do %>
        <p class="text-xs text-gray-500 mb-8">No apps yet.</p>
      <% else %>
        <div class="overflow-x-auto mb-3">
          <table id="oauth-providers" class="w-full text-sm">
            <thead>
              <tr class="text-left text-xs text-gray-500 border-b border-gray-200 dark:border-gray-800">
                <th class="py-1.5 pr-4 font-normal">App</th>
                <th class="py-1.5 pr-4 font-normal">Agent</th>
                <th class="py-1.5 pr-4 font-normal">Access</th>
                <th class="py-1.5 font-normal text-right">People</th>
              </tr>
            </thead>
            <tbody>
              <%= for p <- @oauth_providers do %>
                <tr class="border-b border-gray-100 dark:border-gray-900">
                  <td class="py-2 pr-4 text-gray-900 dark:text-white">
                    <span class="inline-flex items-center gap-2"><.logo name={p.preset || p.name} /><%= p.name %></span>
                  </td>
                  <td class="py-2 pr-4 text-xs text-gray-600 dark:text-gray-400"><%= agent_label(@agents, p.agent_id) %></td>
                  <td class="py-2 pr-4 text-xs text-gray-600 dark:text-gray-400 break-all" title={Enum.join(p.scopes, " ")}><%= scope_list(p.scopes) %></td>
                  <td class="py-2 text-xs text-gray-600 dark:text-gray-400 text-right"><%= Enum.count(@oauth_grants, &(&1.provider_id == p.id)) %></td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
        <%= if @oauth_grants == [] do %>
          <p class="text-xs text-gray-500 mb-8">Nobody has signed in yet.</p>
        <% else %>
          <div class="overflow-x-auto mb-8">
            <table id="oauth-grants" class="w-full text-sm">
              <thead>
                <tr class="text-left text-xs text-gray-500 border-b border-gray-200 dark:border-gray-800">
                  <th class="py-1.5 pr-4 font-normal">Person</th>
                  <th class="py-1.5 pr-4 font-normal">Signed in as</th>
                  <th class="py-1.5 pr-4 font-normal">Agent</th>
                  <th class="py-1.5 pr-4 font-normal">Status</th>
                  <th class="py-1.5 pr-4 font-normal">Last used</th>
                  <th class="py-1.5 font-normal"></th>
                </tr>
              </thead>
              <tbody>
                <%= for g <- @oauth_grants do %>
                  <tr class="border-b border-gray-100 dark:border-gray-900">
                    <td class="py-2 pr-4">
                      <div class="text-gray-900 dark:text-white"><%= g.person_name || g.person_id %></div>
                      <div :if={g.person_name} class="text-xs font-mono text-gray-500"><%= g.person_id %></div>
                    </td>
                    <td class="py-2 pr-4 text-xs text-gray-600 dark:text-gray-400">
                      <span class="inline-flex items-center gap-2"><.logo name={g.provider.preset || g.provider.name} class="font-mono w-3.5 h-3.5" /><%= if g.identity do %><span class="text-gray-900 dark:text-white"><%= g.identity %></span><% else %><%= g.provider.name %><% end %></span>
                    </td>
                    <td class="py-2 pr-4 text-xs text-gray-600 dark:text-gray-400"><%= g.agent.name %></td>
                    <td class={["py-2 pr-4 text-xs whitespace-nowrap", if(g.status == "active", do: "text-green-600", else: "text-yellow-700 dark:text-yellow-500")]} title={g.status_detail}>
                      ● <%= if g.status == "active", do: "connected", else: "sign in again" %>
                    </td>
                    <td class="py-2 pr-4 text-xs text-gray-600 dark:text-gray-400 whitespace-nowrap">
                      <%= if g.last_used_at do %><.local_time id={"grant-used-#{g.id}"} at={g.last_used_at} /><% else %>never<% end %>
                    </td>
                    <td class="py-2 text-right">
                      <button phx-click="revoke_grant" phx-value-id={g.id} data-confirm={"Forget #{g.person_name || g.person_id}'s #{g.provider.name} sign-in?"} class="text-xs text-red-700 dark:text-red-500 hover:underline">Revoke</button>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      <% end %>

      <h2 class="section-title">Recent calls</h2>
      <%= if @uses == [] do %>
        <p class="text-xs text-gray-500 mb-8">No calls yet.</p>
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
        <h2 class="section-title !mb-0">Add a credential</h2>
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
            <select name="agent_id" required
              class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
              <option value="">choose</option>
              <%= for agent <- @agents do %>
                <option value={agent.id}><%= agent.slug %></option>
              <% end %>
              <option value="all">every agent, new ones too</option>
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
            <label class="text-xs text-gray-500 block mb-1">Allowed hosts</label>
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

  defp shared_label(%Credential{every_agent: true}, _names), do: "every agent"

  defp shared_label(%Credential{} = c, names) do
    case Enum.uniq(List.wrap(c.agent_id) ++ c.shared_with) do
      [] -> "no agent yet"
      ids -> Enum.map_join(ids, ", ", &(names[&1] || "agent #{&1}"))
    end
  end

  defp agent_label(_agents, nil), do: "every Agent"
  defp agent_label(agents, id), do: Enum.find_value(agents, "Agent #{id}", &(&1.id == id && &1.name))

  # Google's scopes are URLs; show their last part ("gmail.readonly").
  defp scope_list(scopes) do
    Enum.map_join(scopes, ", ", &(&1 |> String.trim_trailing("/") |> String.split("/") |> List.last()))
  end

  defp kind_label(%Credential{oauth_provider: p}) when is_binary(p), do: "sign-in per person"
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
