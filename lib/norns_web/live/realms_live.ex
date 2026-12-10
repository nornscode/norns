defmodule NornsWeb.RealmsLive do
  @moduledoc """
  Admin screen for realms and API keys: create a realm, mint a key over all
  realms or some, revoke any key. A new key's token is shown once, here.
  """

  use NornsWeb, :live_view

  alias Norns.{Realms, Tenants}
  alias Norns.Tenants.ApiKey

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Realms & keys")

    case load_tenant(session) do
      {:ok, tenant} ->
        {:ok,
         socket
         |> assign(tenant: tenant, current_tenant: tenant, new_token: nil, realm_error: nil, key_error: nil)
         |> load()}

      :error ->
        {:ok, assign(socket, tenant: nil, current_tenant: nil, realms: [], keys: [], counts: %{})}
    end
  end

  @impl true
  def handle_event("create_realm", %{"name" => name} = params, socket) do
    attrs = %{"name" => String.trim(name), "slug" => String.trim(params["slug"] || "")}
    attrs = if attrs["slug"] == "", do: Map.delete(attrs, "slug"), else: attrs

    case Realms.create_realm(socket.assigns.tenant.id, attrs) do
      {:ok, _realm} -> {:noreply, socket |> assign(realm_error: nil) |> load()}
      {:error, changeset} -> {:noreply, assign(socket, realm_error: errors(changeset))}
    end
  end

  def handle_event("delete_realm", %{"id" => id}, socket) do
    case Realms.delete_realm(socket.assigns.tenant.id, id) do
      {:ok, _} -> {:noreply, socket |> assign(realm_error: nil) |> load()}
      {:error, :not_empty} -> {:noreply, assign(socket, realm_error: "That realm still has agents.")}
      {:error, :default_realm} -> {:noreply, assign(socket, realm_error: "The default realm stays.")}
      {:error, :not_found} -> {:noreply, load(socket)}
    end
  end

  def handle_event("create_key", params, socket) do
    realms =
      case params["access"] do
        "some" -> Map.get(params, "realm_ids", [])
        _ -> "all"
      end

    attrs = %{name: String.trim(params["name"] || ""), scope: %{"kind" => "api", "realms" => realms}}

    case Tenants.create_api_key(socket.assigns.tenant.id, attrs) do
      {:ok, key} ->
        {:noreply, socket |> assign(new_token: %{name: key.name, token: key.token}, key_error: nil) |> load()}

      {:error, changeset} ->
        {:noreply, assign(socket, key_error: errors(changeset))}
    end
  end

  def handle_event("revoke_key", %{"name" => name}, socket) do
    Tenants.revoke_api_key(socket.assigns.tenant.id, name)
    {:noreply, socket |> assign(new_token: nil) |> load()}
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, new_token: nil)}
  end

  defp load(%{assigns: %{tenant: tenant}} = socket) do
    assign(socket,
      realms: Realms.list_realms(tenant.id),
      counts: Realms.agent_counts(tenant.id),
      keys: Tenants.list_api_keys(tenant.id)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @tenant == nil do %>
      <div class="mt-20 text-center text-gray-500">
        <p class="text-lg mb-2">Not authenticated</p>
        <p class="text-sm">Append <code class="text-gray-600 dark:text-gray-400">?token=your-api-key</code> to the URL</p>
      </div>
    <% else %>
      <h1 class="text-xl font-bold text-gray-900 dark:text-white mb-1">Realms</h1>
      <p class="text-xs text-gray-500 mb-4">
        A realm isolates agents: they see, launch and inspect only agents and runs of their own realm.
        Workers and gards stay tenant-wide.
      </p>

      <%= if @realm_error do %>
        <div class="bg-red-50 dark:bg-red-900/30 border border-red-300 dark:border-red-800 text-red-700 dark:text-red-300 px-3 py-1.5 rounded mb-3 text-xs">
          <%= @realm_error %>
        </div>
      <% end %>

      <div class="space-y-2 mb-3">
        <%= for realm <- @realms do %>
          <div class="flex items-center gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-4 py-2">
            <.link navigate={"/realms/#{realm.id}"} class="text-sm text-gray-900 dark:text-white hover:text-blue-600 dark:hover:text-blue-400"><%= realm.name %></.link>
            <code class="text-xs text-gray-500"><%= realm.slug %></code>
            <span class="text-xs text-gray-500">#<%= realm.id %></span>
            <span class="text-xs text-gray-500"><%= Map.get(@counts, realm.id, 0) %> agents</span>
            <%= if realm.slug != "default" and Map.get(@counts, realm.id, 0) == 0 do %>
              <button phx-click="delete_realm" phx-value-id={realm.id}
                class="ml-auto text-xs text-red-600 hover:text-red-700">delete</button>
            <% end %>
          </div>
        <% end %>
      </div>

      <form phx-submit="create_realm" class="flex items-end gap-2 mb-10">
        <div>
          <label class="text-xs text-gray-500 block mb-1">New realm</label>
          <input type="text" name="name" required placeholder="GoodHype"
            class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div>
          <label class="text-xs text-gray-500 block mb-1">Slug (optional)</label>
          <input type="text" name="slug" placeholder="goodhype"
            class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <button type="submit"
          class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-2 rounded">Create realm</button>
      </form>

      <h1 class="text-xl font-bold text-gray-900 dark:text-white mb-1">API keys</h1>
      <p class="text-xs text-gray-500 mb-4">
        A key over all realms has the tenant's full power. A key over some realms reaches only their agents,
        runs, conversations, triggers, hooks and run webhooks, and cannot manage keys, realms, gards or workers.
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
          <p class="text-xs text-gray-500">No keys in the table yet. Legacy tenant keys keep working but are not listed.</p>
        <% end %>
        <%= for key <- @keys do %>
          <div class="flex items-center gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-4 py-2">
            <span class="text-sm text-gray-900 dark:text-white"><%= key.name %></span>
            <span class="text-xs text-gray-500"><%= describe(key, @realms) %></span>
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
            class="bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-3 py-1.5 text-sm text-gray-900 dark:text-white" />
        </div>
        <div class="text-sm text-gray-900 dark:text-white space-y-1">
          <label class="flex items-center gap-2">
            <input type="radio" name="access" value="all" checked /> All realms (full power)
          </label>
          <label class="flex items-center gap-2">
            <input type="radio" name="access" value="some" /> Only these realms:
          </label>
          <div class="pl-6 flex flex-wrap gap-3">
            <%= for realm <- @realms do %>
              <label class="flex items-center gap-1 text-xs">
                <input type="checkbox" name="realm_ids[]" value={realm.id} /> <%= realm.slug %>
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

  defp describe(%ApiKey{scope: %{"kind" => "worker", "gard_id" => gard_id}}, _realms), do: "worker · gard ##{gard_id}"

  defp describe(%ApiKey{} = key, realms) do
    case ApiKey.realms(key) do
      :all ->
        "all realms"

      ids ->
        slugs = for id <- ids, realm = Enum.find(realms, &(&1.id == id)), do: realm.slug
        "realms: " <> Enum.join(slugs, ", ")
    end
  end

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn {k, v} -> "#{k}: #{Enum.join(List.wrap(v), ", ")}" end)
  end

  defp load_tenant(%{"tenant_id" => tenant_id}) do
    {:ok, Norns.Tenants.get_tenant!(tenant_id)}
  rescue
    _ -> :error
  end

  defp load_tenant(_), do: :error
end
