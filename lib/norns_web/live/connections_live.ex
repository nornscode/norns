defmodule NornsWeb.ConnectionsLive do
  @moduledoc """
  Connections: the account's messaging identities and the directory of
  connectors to add more (`/connections`), and one connection with the
  Agents it reaches and its recent messages (`/connections/:id`).
  """

  use NornsWeb, :live_view

  alias Norns.Connections
  alias Norns.Connections.{Catalog, Gateways, Host}

  import NornsWeb.BrandLogos, only: [logo: 1]

  @impl true
  def mount(_params, session, socket) do
    case load_account(session) do
      {:ok, account} ->
        if connected?(socket),
          do: Phoenix.PubSub.subscribe(Norns.PubSub, Connections.topic(account.id))

        {:ok,
         assign(socket,
           account: account,
           current_account: account,
           connecting: nil,
           connect_hosted: false,
           form_error: nil,
           route_error: nil
         )}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil, page_title: "Connections")}
    end
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{account: nil}} = socket), do: {:noreply, socket}

  def handle_params(%{"id" => id}, _uri, socket) do
    case Connections.get_connection(socket.assigns.account.id, id) do
      nil ->
        {:noreply,
         socket |> put_flash(:error, "No such connection") |> push_navigate(to: "/connections")}

      connection ->
        {:noreply,
         socket |> assign(page_title: connection.name, connection: connection) |> load_show()}
    end
  end

  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       page_title: "Connections",
       connection: nil,
       connecting: params["connect"],
       connect_hosted: Host.hosts?(params["connect"])
     )
     |> load_index()}
  end

  # -- events ----------------------------------------------------------------

  @impl true
  def handle_event("connect", %{"connector" => connector}, socket) do
    {:noreply,
     assign(socket,
       connecting: connector,
       connect_hosted: Host.hosts?(connector),
       form_error: nil
     )}
  end

  def handle_event("connect_form", params, socket) do
    {:noreply, assign(socket, connect_hosted: params["hosted"] == "true")}
  end

  def handle_event("cancel_connect", _params, socket) do
    {:noreply, assign(socket, connecting: nil, form_error: nil)}
  end

  def handle_event("create", params, socket) do
    account = socket.assigns.account

    attrs = %{
      "account_id" => account.id,
      "name" => String.trim(params["name"] || ""),
      "connector" => params["connector"],
      "config" => Map.reject(params["config"] || %{}, fn {_k, v} -> v == "" end),
      "agent_id" => if(params["agent_id"] in [nil, ""], do: nil, else: params["agent_id"]),
      "hosted" => params["hosted"] == "true"
    }

    case Connections.create_connection(attrs, params["secrets"] || %{}) do
      {:ok, connection} ->
        {:noreply, push_navigate(socket, to: "/connections/#{connection.id}")}

      {:error, :invalid_secrets} ->
        {:noreply, assign(socket, form_error: "Secrets must be text.")}

      {:error, changeset} ->
        {:noreply, assign(socket, form_error: errors(changeset))}
    end
  end

  def handle_event("revoke_grant", %{"id" => id}, socket) do
    case Norns.OAuth.get_grant(socket.assigns.account.id, id) do
      nil -> {:noreply, socket}
      grant ->
        {:ok, _} = Norns.OAuth.revoke_grant(grant)
        {:noreply, socket |> put_flash(:info, "Sign-in revoked") |> load_index()}
    end
  end

  def handle_event("toggle", _params, %{assigns: %{connection: connection}} = socket) do
    {:ok, connection} =
      Connections.update_connection(connection, %{"enabled" => not connection.enabled})

    {:noreply, socket |> assign(connection: connection) |> load_show()}
  end

  def handle_event(
        "rotate",
        %{"secrets" => secrets},
        %{assigns: %{connection: connection}} = socket
      ) do
    secrets = Map.reject(secrets, fn {_k, v} -> v == "" end)

    case Connections.update_connection(connection, %{}, secrets) do
      {:ok, connection} ->
        {:noreply, socket |> assign(connection: connection, form_error: nil) |> load_show()}

      _ ->
        {:noreply, assign(socket, form_error: "Could not save those secrets.")}
    end
  end

  def handle_event("set_agent", params, %{assigns: %{connection: connection}} = socket) do
    agent_id = if params["agent_id"] in [nil, ""], do: nil, else: params["agent_id"]

    case Connections.update_connection(connection, %{"agent_id" => agent_id}) do
      {:ok, connection} ->
        {:noreply, socket |> assign(connection: connection, form_error: nil) |> load_show()}

      _ ->
        {:noreply, assign(socket, form_error: "Could not change who may use it.")}
    end
  end

  def handle_event("add_route", params, %{assigns: %{connection: connection}} = socket) do
    {agent_id, subagent} =
      case String.split(params["target"] || "", ":", parts: 2) do
        [agent_id, subagent] -> {agent_id, subagent}
        _ -> {nil, nil}
      end

    attrs = %{
      "agent_id" => agent_id,
      "subagent" => subagent,
      "match" => route_match(params)
    }

    case Connections.create_route(connection, attrs) do
      {:ok, _route} ->
        {:noreply, socket |> assign(route_error: nil) |> load_show()}

      {:error, :agent} ->
        {:noreply, assign(socket, route_error: "That Agent may not use this connection.")}

      {:error, _} ->
        {:noreply, assign(socket, route_error: "Pick a subagent to send messages to.")}
    end
  end

  def handle_event("remove_route", %{"id" => id}, %{assigns: %{connection: connection}} = socket) do
    case Connections.get_route(connection, id) do
      nil -> :ok
      route -> Connections.delete_route(connection, route)
    end

    {:noreply, load_show(socket)}
  end

  def handle_event("delete", _params, %{assigns: %{connection: connection}} = socket) do
    {:ok, _} = Connections.delete_connection(connection)
    {:noreply, push_navigate(socket, to: "/connections")}
  end

  # -- live updates ----------------------------------------------------------

  @impl true
  def handle_info(_message, %{assigns: %{connection: %{} = connection}} = socket) do
    case Connections.get_connection(socket.assigns.account.id, connection.id) do
      nil -> {:noreply, push_navigate(socket, to: "/connections")}
      connection -> {:noreply, socket |> assign(connection: connection) |> load_show()}
    end
  end

  def handle_info(_message, socket), do: {:noreply, load_index(socket)}

  # -- loading ---------------------------------------------------------------

  defp load_index(socket) do
    account = socket.assigns.account

    connections =
      Enum.map(Connections.list_connections(account.id), fn c ->
        %{
          connection: c,
          bindings: Connections.bindings(c),
          counts: Connections.recent_counts(c.id),
          gateway: Gateways.owner_worker(c.id)
        }
      end)

    assign(socket,
      connections: connections,
      directory: Catalog.directory(Gateways.declared(account.id)),
      host_title: Host.title(),
      agents: Norns.Agents.list_agents(account.id),
      oauth_providers: Norns.OAuth.list_providers(account.id),
      oauth_grants: Norns.OAuth.list_grants(account.id),
      oauth_redirect: Norns.OAuth.redirect_uri()
    )
  end

  defp agent_label(_agents, nil), do: "every Agent"
  defp agent_label(agents, id), do: Enum.find_value(agents, "Agent #{id}", &(&1.id == id && &1.name))

  defp load_show(socket) do
    connection = socket.assigns.connection

    slugs =
      socket.assigns.account.id |> Norns.Agents.list_all_agents() |> Map.new(&{&1.id, &1.slug})

    agents = Norns.Agents.list_agents(socket.assigns.account.id)

    assign(socket,
      bindings: Connections.bindings(connection),
      targets: Connections.route_targets(connection, agents),
      messages: Connections.list_messages(connection.id, 50),
      counts: Connections.recent_counts(connection.id),
      gateway: Gateways.owner_worker(connection.id),
      entry:
        Catalog.get(connection.connector) ||
          %{"title" => connection.connector, "secrets" => connection.secret_names},
      agent_names: slugs,
      agents: agents,
      unheld: Gateways.unheld_reason(connection, slugs),
      host_title: Host.title(),
      setup: Host.setup(connection),
      secret_fields:
        if(connection.hosted,
          do: Host.secrets(connection.connector),
          else: (Catalog.get(connection.connector) || %{})["secrets"] || []
        )
    )
  end

  # -- render ----------------------------------------------------------------

  @impl true
  def render(%{account: nil} = assigns) do
    ~H"""
    <div class="mt-20 text-center text-gray-500">
      <p class="text-lg mb-2">Not authenticated</p>
      <p class="text-sm">Append <code class="text-gray-600 dark:text-gray-400">?token=your-api-key</code> to the URL</p>
    </div>
    """
  end

  def render(%{connection: %{}} = assigns) do
    ~H"""
    <div class="mb-1 text-xs text-gray-500"><.link navigate="/connections" class="hover:underline">connections</.link> /</div>
    <div class="flex flex-wrap items-center gap-3 mb-1">
      <.logo name={@connection.connector} class="w-6 h-6" />
      <h1 class="text-xl font-bold text-gray-900 dark:text-white"><%= @connection.name %></h1>
      <span class="text-xs text-gray-500"><%= @entry["title"] %></span>
      <span class={["text-xs", status_class(@connection, @gateway)]}>● <%= status_label(@connection, @gateway) %></span>
    </div>
    <p class="text-xs text-gray-500 mb-6">
      <%= if @connection.identity do %><%= @connection.identity %> · <% end %>
      <%= cond do %>
        <% @connection.hosted and @gateway -> %>hosted by <%= @host_title %>
        <% @gateway -> %>held by <%= @gateway %>
        <% @connection.hosted -> %>hosted by <%= @host_title || "the host" %>, not running
        <% true -> %>no gateway holds it
      <% end %>
      <%= if @connection.status_detail do %> · <%= @connection.status_detail %><% end %>
    </p>
    <%= if @unheld do %>
      <p class="text-xs text-amber-700 dark:text-amber-500 -mt-4 mb-6"><%= @unheld %></p>
    <% end %>

    <%= if @setup != [] do %>
      <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Setup</h2>
      <ol class="list-decimal ml-5 mb-6 space-y-1.5 text-sm text-gray-700 dark:text-gray-300">
        <%= for step <- @setup do %>
          <li>
            <%= if step["href"] do %>
              <a href={step["href"]} target="_blank" rel="noopener" class="text-blue-700 dark:text-blue-500 hover:underline"><%= step["text"] %></a>
            <% else %>
              <%= step["text"] %>
            <% end %>
            <%= if step["value"] do %>
              <code class="ml-1 text-xs bg-gray-100 dark:bg-gray-900 px-1.5 py-0.5 rounded select-all"><%= step["value"] %></code>
            <% end %>
          </li>
        <% end %>
      </ol>
    <% end %>

    <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Routes to</h2>
    <%= if @bindings == [] do %>
      <p class="text-xs text-gray-500 mb-3">
        Nothing hears this connection yet. Add a route below, or a channel in an Agent's definition:
        <code class="text-gray-600 dark:text-gray-400"><%= binding_example(@connection) %></code>
      </p>
    <% else %>
      <div class="overflow-x-auto mb-3">
        <table id="routes" class="w-full text-sm">
          <thead>
            <tr class="text-left text-xs text-gray-500 border-b border-gray-200 dark:border-gray-800">
              <th class="py-1.5 pr-4 font-normal">Agent</th>
              <th class="py-1.5 pr-4 font-normal">Subagent</th>
              <th class="py-1.5 pr-4 font-normal">Takes</th>
              <th class="py-1.5 pr-4 font-normal">Set in</th>
              <th class="py-1.5 font-normal"></th>
            </tr>
          </thead>
          <tbody>
            <%= for %{agent: agent, channel: channel, route: route} <- @bindings do %>
              <tr class="border-b border-gray-100 dark:border-gray-900">
                <td class="py-1.5 pr-4"><.link navigate={"/agents/#{agent.slug}"} class="text-blue-700 dark:text-blue-500 hover:underline"><%= agent.name || agent.slug %></.link></td>
                <td class="py-1.5 pr-4 text-gray-900 dark:text-white"><%= channel["subagent"] %></td>
                <td class="py-1.5 pr-4 text-xs text-gray-600 dark:text-gray-400"><%= describe_match(channel["match"]) %></td>
                <td class="py-1.5 pr-4 text-xs text-gray-500">
                  <%= if route, do: "this page", else: "definition (channel #{channel["name"]})" %>
                </td>
                <td class="py-1.5 text-right">
                  <%= if route do %>
                    <button phx-click="remove_route" phx-value-id={route.id} class="text-xs text-red-600 hover:text-red-700">Remove</button>
                  <% end %>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    <% end %>
    <%= if @targets == [] do %>
      <p class="text-xs text-gray-500 mb-6">No live subagent may use this connection, so there is nothing to route to.</p>
    <% else %>
      <form id="add-route" phx-submit="add_route" class="flex flex-wrap items-end gap-3 mb-6">
        <div>
          <label class="text-xs text-gray-500 block mb-1">Send messages to</label>
          <select name="target" class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
            <%= for {agent, subagents} <- @targets do %>
              <optgroup label={agent.name || agent.slug}>
                <%= for sub <- subagents do %><option value={"#{agent.id}:#{sub.name}"}><%= sub.name %></option><% end %>
              </optgroup>
            <% end %>
          </select>
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Which messages</label>
          <select name="takes" class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
            <option value="mentions">Mentions and DMs</option>
            <option value="dms">DMs only</option>
            <option value="not_dms">Everything but DMs</option>
            <option value="all">Every message</option>
          </select>
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Only in chats (optional)</label>
          <input type="text" name="chats" placeholder="#eng, C0123"
            class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Only from senders (optional)</label>
          <input type="text" name="senders" placeholder="U0456"
            class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <button type="submit" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Add route</button>
        <%= if @route_error do %><p class="w-full text-xs text-red-600"><%= @route_error %></p><% end %>
      </form>
    <% end %>

    <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Recent messages</h2>
    <%= if @messages == [] do %>
      <p class="text-xs text-gray-500 mb-6">Nothing yet.</p>
    <% else %>
      <div class="space-y-1 mb-6">
        <%= for m <- @messages do %>
          <div class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5 text-sm border-b border-gray-100 dark:border-gray-900 py-1.5">
            <span class="text-xs text-gray-500 w-12 shrink-0"><%= if m.direction == "in", do: "in", else: "out" %></span>
            <span class="text-xs text-gray-500 w-36 shrink-0"><%= who(m) %></span>
            <span class="text-gray-900 dark:text-white min-w-0 flex-1 truncate"><%= m.text %></span>
            <span class={["text-xs shrink-0", message_class(m.status)]}><%= m.status %></span>
            <%= if m.run_id do %>
              <.link navigate={"/runs/#{m.run_id}"} class="text-xs text-blue-700 dark:text-blue-500 hover:underline shrink-0">run #<%= m.run_id %></.link>
            <% end %>
            <span class="text-xs text-gray-500 shrink-0"><%= Calendar.strftime(m.inserted_at, "%b %d %H:%M") %></span>
          </div>
        <% end %>
      </div>
    <% end %>

    <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Settings</h2>
    <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 space-y-3 text-sm">
      <p class="text-xs text-gray-500">
        Secrets set: <%= if @connection.secret_names == [], do: "none", else: Enum.join(@connection.secret_names, ", ") %>.
        They are encrypted and never shown again; enter a new value to replace one.
      </p>
      <form phx-submit="set_agent" class="flex flex-wrap items-end gap-3">
        <div>
          <label class="text-xs text-gray-500 block mb-1">Who may use it</label>
          <select name="agent_id" class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
            <option value="" selected={is_nil(@connection.agent_id)}>Any Agent in the account</option>
            <%= for agent <- @agents do %><option value={agent.id} selected={agent.id == @connection.agent_id}>Only <%= agent.slug %></option><% end %>
          </select>
        </div>
        <button type="submit" class="text-xs border border-gray-300 dark:border-gray-700 text-gray-900 dark:text-white px-3 py-2 rounded">Save</button>
      </form>
      <%= if @form_error do %><p class="text-xs text-red-600"><%= @form_error %></p><% end %>
      <form phx-submit="rotate" class="flex flex-wrap items-end gap-3">
        <%= for name <- Enum.uniq(@secret_fields ++ @connection.secret_names) do %>
          <div>
            <label class="text-xs text-gray-500 block mb-1"><%= name %></label>
            <input type="password" name={"secrets[#{name}]"} autocomplete="off" placeholder="unchanged"
              class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
          </div>
        <% end %>
        <button type="submit" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Save secrets</button>
      </form>
      <div class="flex flex-wrap gap-4 pt-1">
        <button phx-click="toggle" class="text-xs text-gray-600 dark:text-gray-400 hover:underline"><%= if @connection.enabled, do: "Pause", else: "Resume" %></button>
        <button phx-click="delete" data-confirm={"Remove #{@connection.name}? Agents that route from it stop hearing it."}
          class="text-xs text-red-600 hover:text-red-700">Remove</button>
      </div>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-between gap-3 mb-2">
      <h1 class="text-xl font-bold text-gray-900 dark:text-white">Connections</h1>
    </div>
    <p class="text-xs text-gray-500 mb-6">Where your agents hear people and reply.</p>

    <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Connected</h2>
    <%= if @connections == [] do %>
      <p class="text-xs text-gray-500 mb-8">None yet.</p>
    <% else %>
      <div class="overflow-x-auto mb-8">
        <table id="connections" class="w-full text-sm">
          <thead>
            <tr class="text-left text-xs text-gray-500 border-b border-gray-200 dark:border-gray-800">
              <th class="py-1.5 pr-4 font-normal">Name</th>
              <th class="py-1.5 pr-4 font-normal">Status</th>
              <th class="py-1.5 pr-4 font-normal">Routes to</th>
              <th class="py-1.5 font-normal text-right">Last day</th>
            </tr>
          </thead>
          <tbody>
            <%= for %{connection: c, bindings: bindings, counts: counts, gateway: gateway} <- @connections do %>
              <tr class="border-b border-gray-100 dark:border-gray-900">
                <td class="py-2 pr-4">
                  <div class="flex items-center gap-2.5">
                    <.logo name={c.connector} class="w-5 h-5" />
                    <div>
                      <.link navigate={"/connections/#{c.id}"} class="text-blue-700 dark:text-blue-500 hover:underline"><%= c.name %></.link>
                      <div class="text-xs text-gray-500"><%= title(@directory, c.connector) %><%= if c.identity do %> · <%= c.identity %><% end %></div>
                    </div>
                  </div>
                </td>
                <td class={["py-2 pr-4 text-xs whitespace-nowrap", status_class(c, gateway)]}>● <%= status_label(c, gateway) %></td>
                <td class="py-2 pr-4 text-xs text-gray-600 dark:text-gray-400">
                  <%= if bindings == [], do: "nothing yet", else: bindings |> Enum.map(&"#{&1.agent.slug} / #{&1.channel["subagent"]}") |> Enum.uniq() |> Enum.join(", ") %>
                </td>
                <td class="py-2 text-xs text-gray-600 dark:text-gray-400 text-right whitespace-nowrap">
                  <%= Map.get(counts, "started", 0) %> in<%= if Map.get(counts, "unrouted", 0) > 0 do %>, <span class="text-yellow-700 dark:text-yellow-500"><%= counts["unrouted"] %> unrouted</span><% end %>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    <% end %>

    <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Personal sign-ins</h2>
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
                    <span class="inline-flex items-center gap-2"><.logo name={g.provider.preset || g.provider.name} class="w-3.5 h-3.5" /><%= if g.identity do %><span class="text-gray-900 dark:text-white"><%= g.identity %></span><% else %><%= g.provider.name %><% end %></span>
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

    <h2 class="text-xs uppercase tracking-wide text-gray-500 mb-2">Add a connection</h2>
    <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3 items-start">
      <%= for entry <- @directory do %>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-4 flex flex-col">
          <div class="flex items-center gap-2.5 mb-1">
            <.logo name={entry["name"]} class="w-5 h-5" />
            <span class="text-sm font-medium text-gray-900 dark:text-white"><%= entry["title"] %></span>
            <span class={["ml-auto text-xs", if(entry["served"] or entry["hosted"], do: "text-green-600", else: "text-gray-500")]}>
              <%= cond do %>
                <% entry["hosted"] -> %>hosted
                <% entry["served"] -> %>ready
                <% true -> %>needs a gateway
              <% end %>
            </span>
          </div>
          <p class="text-xs text-gray-600 dark:text-gray-400 mb-3 flex-1"><%= entry["summary"] %></p>

          <%= if @connecting == entry["name"] do %>
            <form phx-submit="create" phx-change="connect_form" class="space-y-2">
              <%= if entry["needs"] not in [nil, ""] do %>
                <p class="text-xs text-gray-500">Needs: <%= entry["needs"] %></p>
              <% end %>
              <input type="hidden" name="connector" value={entry["name"]} />
              <%= if entry["hosted"] do %>
                <div>
                  <label class="text-xs text-gray-500 block mb-1">Who listens</label>
                  <select name="hosted" class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
                    <option value="true" selected={@connect_hosted}><%= @host_title %></option>
                    <option value="false" selected={not @connect_hosted}>Your own gateway worker</option>
                  </select>
                </div>
              <% end %>
              <div>
                <label class="text-xs text-gray-500 block mb-1">Name</label>
                <input type="text" name="name" required placeholder={"#{entry["name"]}-main"}
                  class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
              </div>
              <%= for field <- entry["config"] || [] do %>
                <div>
                  <label class="text-xs text-gray-500 block mb-1"><%= field %></label>
                  <input type="text" name={"config[#{field}]"}
                    class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
                </div>
              <% end %>
              <%= if @connect_hosted do %>
                <p class="text-xs text-gray-500">Setup steps and secrets are on the next page.</p>
              <% end %>
              <%= for field <- if(@connect_hosted, do: [], else: entry["secrets"] || []) do %>
                <div>
                  <label class="text-xs text-gray-500 block mb-1"><%= field %> (secret)</label>
                  <input type="password" name={"secrets[#{field}]"} autocomplete="off"
                    class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
                </div>
              <% end %>
              <div>
                <label class="text-xs text-gray-500 block mb-1">Who may use it</label>
                <select name="agent_id" class="w-full bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white">
                  <option value="">Any Agent in the account</option>
                  <%= for agent <- @agents do %><option value={agent.id}>Only <%= agent.slug %></option><% end %>
                </select>
              </div>
              <%= if @form_error do %><p class="text-xs text-red-600"><%= @form_error %></p><% end %>
              <div class="flex gap-3 pt-1">
                <button type="submit" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Connect</button>
                <button type="button" phx-click="cancel_connect" class="text-xs text-gray-500 hover:underline">Cancel</button>
              </div>
            </form>
          <% else %>
            <button phx-click="connect" phx-value-connector={entry["name"]}
              class="self-start text-xs border border-gray-300 dark:border-gray-700 text-gray-900 dark:text-white px-3 py-1.5 rounded hover:bg-gray-100 dark:hover:bg-gray-800">Connect</button>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  # -- helpers ---------------------------------------------------------------

  defp route_match(params) do
    takes =
      case params["takes"] do
        "mentions" -> %{"mention" => true}
        "dms" -> %{"dm" => true}
        "not_dms" -> %{"dm" => false}
        _ -> %{}
      end

    Map.merge(takes, %{"chats" => params["chats"], "senders" => params["senders"]})
  end

  # Google's scopes are URLs; show their last part ("gmail.readonly").
  defp scope_list(scopes) do
    scopes
    |> Enum.map(&(&1 |> String.trim_trailing("/") |> String.split("/") |> List.last()))
    |> Enum.join(", ")
  end

  defp binding_example(connection) do
    Jason.encode!(%{
      "name" => connection.connector,
      "connection" => connection.name,
      "subagent" => "..."
    })
  end

  defp title(directory, connector) do
    case Enum.find(directory, &(&1["name"] == connector)) do
      nil -> connector
      entry -> entry["title"]
    end
  end

  # The stored status is the holding gateway's last word; with no gateway
  # holding the connection now, nothing is listening, whatever it said.
  defp status_label(%{enabled: false}, _gateway), do: "paused"
  defp status_label(%{hosted: true}, nil), do: "not running"
  defp status_label(_connection, nil), do: "waiting for a gateway"
  defp status_label(%{status: "listening"}, _gateway), do: "listening"
  defp status_label(%{status: "error"}, _gateway), do: "error"
  defp status_label(_connection, _gateway), do: "starting"

  defp status_class(%{enabled: false}, _gateway), do: "text-gray-500"
  defp status_class(_connection, nil), do: "text-yellow-600"
  defp status_class(%{status: "listening"}, _gateway), do: "text-green-600"
  defp status_class(%{status: "error"}, _gateway), do: "text-red-600"
  defp status_class(_connection, _gateway), do: "text-yellow-600"

  defp message_class("started"), do: "text-gray-500"
  defp message_class("sent"), do: "text-gray-500"

  defp message_class(s) when s in ["unrouted", "queued", "pending"],
    do: "text-yellow-700 dark:text-yellow-500"

  defp message_class(s) when s in ["failed", "refused"], do: "text-red-600"
  defp message_class(_), do: "text-gray-500"

  defp who(%{direction: "out", detail: kind}), do: "→ #{kind}"

  defp who(%{address: %{"sender" => %{"name" => name}} = address}) when is_binary(name),
    do: "#{name}#{where(address)}"

  defp who(%{address: address}), do: String.trim_leading(where(address), " in ")

  defp where(%{"dm" => true}), do: " (DM)"
  defp where(%{"chat_name" => name}) when is_binary(name), do: " in #{name}"
  defp where(%{"chat" => chat}), do: " in #{chat}"
  defp where(_), do: ""

  defp describe_match(match) when match in [nil, %{}], do: "every message"

  defp describe_match(match) do
    [
      match["dm"] == true && "DMs",
      match["dm"] == false && "not DMs",
      match["mention"] == true && "mentions",
      is_list(match["chats"]) && "in " <> Enum.join(match["chats"], ", "),
      is_list(match["senders"]) && "from " <> Enum.join(match["senders"], ", ")
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
