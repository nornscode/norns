defmodule NornsWeb.EventsLive do
  @moduledoc """
  The account's event bus (`Norns.Events`): the latest events, newest first,
  who published each (an Agent, core or the API) and where it went: each
  subscribing trigger's subagent, whether its run started or it is waiting
  for a busy subagent. Live: it listens on the account's events topic.
  """

  use NornsWeb, :live_view

  alias Norns.Events

  @limit 100

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Events")

    case load_account(session) do
      {:ok, account} ->
        if connected?(socket), do: Phoenix.PubSub.subscribe(Norns.PubSub, Events.topic(account.id))
        {:ok, socket |> assign(account: account, current_account: account) |> load()}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil)}
    end
  end

  @impl true
  def handle_info(_msg, %{assigns: %{account: nil}} = socket), do: {:noreply, socket}
  def handle_info(_msg, socket), do: {:noreply, load(socket)}

  defp load(socket), do: assign(socket, events: Events.list(socket.assigns.account.id, limit: @limit))

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @account == nil do %>
      <div class="mt-20 text-center text-gray-500"><p class="text-lg mb-2">Not authenticated</p></div>
    <% else %>
      <div class="mb-6">
        <h1 class="page-title">Events</h1>
        <p class="text-xs text-gray-500 mt-1">
          What agents, Norns and outside systems announced, and which event triggers it reached. An agent publishes with the
          <code>publish</code> built-in; others subscribe with an event trigger.
        </p>
      </div>

      <p :if={@events == []} id="events-empty" class="text-xs text-gray-500">No events yet.</p>

      <div id="events" class="space-y-1">
        <div :for={e <- @events} id={"event-#{e.id}"} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2">
          <div class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5">
            <span class="font-mono text-xs text-gray-900 dark:text-gray-100"><%= e.name %></span>
            <span class="text-xs text-gray-500"><%= source(e) %></span>
            <.link :if={e.run_id} navigate={"/runs/#{e.run_id}"} class="text-xs text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">run #<%= e.run_id %></.link>
            <.local_time id={"event-#{e.id}-at"} at={e.inserted_at} class="ml-auto text-xs text-gray-500" />
          </div>
          <div :if={e.payload != %{}} class="font-mono text-xs text-gray-600 dark:text-gray-400 truncate mt-0.5"><%= payload(e.payload) %></div>
          <div class="flex flex-wrap gap-x-4 gap-y-0.5 mt-1 text-xs">
            <span :if={e.deliveries == []} class="text-gray-500">no subscribers</span>
            <span :for={d <- e.deliveries} id={"delivery-#{d.id}"} class="whitespace-nowrap">
              <span class={["inline-block w-1.5 h-1.5 rounded-full mr-1 align-middle", dot(d.status)]}></span>
              <span class="text-gray-800 dark:text-gray-200"><%= target(d) %></span>
              <%= cond do %>
                <% d.run_id -> %><.link navigate={"/runs/#{d.run_id}"} class="text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">run #<%= d.run_id %></.link>
                <% d.status == "pending" -> %><span class="text-gray-500">waiting (<%= d.last_error %>)</span>
                <% true -> %><span class="text-gray-500"><%= d.status %><%= if d.last_error, do: ": #{d.last_error}" %></span>
              <% end %>
            </span>
          </div>
        </div>
      </div>
      <p :if={length(@events) == 100} class="text-xs text-gray-500 mt-3">The latest 100. Events are kept 30 days.</p>
    <% end %>
    """
  end

  defp source(%{source: "agent", agent: %{name: name}}), do: "from #{name}"
  defp source(%{source: "core"}), do: "from Norns"
  defp source(%{source: "api"}), do: "from the API"
  defp source(%{source: s}), do: "from #{s}"

  defp target(%{trigger: %{subagent: %{name: name}}}), do: name
  defp target(%{trigger: %{name: name}}), do: name
  defp target(_), do: "deleted trigger"

  defp dot("delivered"), do: "bg-green-500"
  defp dot("pending"), do: "bg-yellow-500"
  defp dot(_), do: "bg-gray-400"

  defp payload(p) do
    text = Jason.encode!(p)
    if String.length(text) > 300, do: String.slice(text, 0, 300) <> "…", else: text
  end

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
