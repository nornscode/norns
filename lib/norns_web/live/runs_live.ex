defmodule NornsWeb.RunsLive do
  @moduledoc """
  The account's runs across every subagent, newest first.

  Filters live in the query string (`?subagent_id=…&status=…&outcome=…`) so a filtered
  view can be linked to and survives a reload. Reads the same query as
  `GET /api/v2/runs`.
  """

  use NornsWeb, :live_view

  alias Norns.{Subagents, Runs}
  alias Norns.Runs.Outcomes

  @refresh_ms 5_000
  @limit 100
  @statuses ~w(pending running waiting completed failed superseded)

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Runs")

    case load_account(session) do
      {:ok, account} ->
        if connected?(socket), do: :timer.send_interval(@refresh_ms, :refresh)

        {:ok,
         assign(socket,
           account: account,
           current_account: account,
           subagents: Subagents.list_subagents(account.id),
           subagent_id: nil,
           status: nil,
           outcome: nil,
           outcome_labels: [],
           runs: []
         )}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil)}
    end
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{account: nil}} = socket), do: {:noreply, socket}

  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign(
        subagent_id: parse_id(params["subagent_id"]),
        status: parse_status(params["status"]),
        outcome: parse_outcome(params["outcome"]),
        outcome_labels: Outcomes.labels(socket.assigns.account.id)
      )
      |> load_runs()

    {:noreply, socket}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      %{"subagent_id" => params["subagent_id"], "status" => params["status"], "outcome" => params["outcome"]}
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)

    path = if query == [], do: "/runs", else: "/runs?" <> URI.encode_query(query)
    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load_runs(socket)}

  defp load_runs(%{assigns: assigns} = socket) do
    runs =
      Runs.list_runs_for_account(assigns.account.id,
        limit: @limit,
        subagent_id: assigns.subagent_id,
        status: assigns.status,
        outcome: outcome_filter(assigns.outcome),
        preload: [:subagent]
      )

    ids = Enum.map(runs, & &1.id)
    assign(socket, runs: runs, models: Runs.models_by_run(ids), outcomes: Outcomes.latest_by_run(ids))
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
        <h1 class="text-xl font-bold text-gray-900 dark:text-white">Runs</h1>
        <form id="runs-filter" phx-change="filter" class="flex items-center gap-2 w-full sm:w-auto">
          <select name="subagent_id"
            class="min-w-0 flex-1 sm:flex-none bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
            <option value="">all subagents</option>
            <option :for={subagent <- @subagents} value={subagent.id} selected={subagent.id == @subagent_id}><%= subagent.name %></option>
          </select>
          <select name="status"
            class="min-w-0 flex-1 sm:flex-none bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
            <option value="">any status</option>
            <option :for={status <- statuses()} value={status} selected={status == @status}><%= status %></option>
          </select>
          <select name="outcome"
            class="min-w-0 flex-1 sm:flex-none bg-white dark:bg-gray-950 border border-gray-300 dark:border-gray-700 rounded px-2 py-1 text-xs text-gray-900 dark:text-white focus:outline-none focus:border-gray-500">
            <option value="">any outcome</option>
            <option value="any" selected={@outcome == "any"}>has an outcome</option>
            <option value="none" selected={@outcome == "none"}>no outcome</option>
            <option :for={label <- outcome_options(@outcome_labels, @outcome)} value={label} selected={label == @outcome}><%= label %></option>
          </select>
        </form>
      </div>

      <%= if @runs == [] do %>
        <p class="text-xs text-gray-500 dark:text-gray-600">No runs match.</p>
      <% else %>
        <div class="space-y-1">
          <.link :for={run <- @runs} id={"run-#{run.id}"} navigate={"/runs/#{run.id}" <> filter_query(@subagent_id, @status, @outcome)}
            class="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 sm:px-4 py-2 hover:border-gray-300 dark:hover:border-gray-700">
            <div class="flex items-center gap-3 min-w-0">
              <span class={["w-1.5 h-1.5 rounded-full shrink-0", status_color(run.status)]}></span>
              <span class="text-xs text-gray-600 dark:text-gray-400 shrink-0">Run #<%= run.id %></span>
              <span class="text-xs text-gray-900 dark:text-gray-200 shrink-0"><%= subagent_name(run) %></span>
              <span class="text-xs text-gray-500 dark:text-gray-600 shrink-0"><%= run.status %></span>
              <span class="hidden sm:inline text-xs text-gray-500 dark:text-gray-600 shrink-0"><%= run.trigger_type %></span>
              <%= if models = @models[run.id] do %>
                <span id={"run-#{run.id}-models"} class="hidden sm:inline text-xs text-gray-500 dark:text-gray-600 shrink-0"><%= Enum.join(models, ", ") %></span>
              <% end %>
              <%= if outcome = @outcomes[run.id] do %>
                <span id={"run-#{run.id}-outcome"} class={["text-xs border rounded px-1.5 shrink-0", outcome_color(outcome)]}><%= outcome["label"] %></span>
              <% end %>
              <%= if preview = input_preview(run) do %>
                <span class="text-xs text-gray-500 truncate"><%= preview %></span>
              <% end %>
            </div>
            <.local_time id={"run-#{run.id}-at"} at={run.inserted_at} class="text-xs text-gray-500 dark:text-gray-600 shrink-0 pl-[18px] sm:pl-0 sm:ml-3" />
          </.link>
        </div>
        <p :if={length(@runs) == limit()} class="text-xs text-gray-500 dark:text-gray-600 mt-3">
          Showing the newest <%= limit() %>.
        </p>
      <% end %>
    <% end %>
    """
  end

  # The run page links back to this list with the same filters.
  defp filter_query(subagent_id, status, outcome) do
    case Enum.reject([subagent_id: subagent_id, status: status, outcome: outcome], fn {_k, v} -> is_nil(v) end) do
      [] -> ""
      query -> "?" <> URI.encode_query(query)
    end
  end

  defp statuses, do: @statuses
  defp limit, do: @limit

  defp parse_id(nil), do: nil

  defp parse_id(value) do
    case Integer.parse(value) do
      {id, ""} -> id
      _ -> nil
    end
  end

  defp parse_status(status) when status in @statuses, do: status
  defp parse_status(_), do: nil

  # "any", "none", or a label.
  defp parse_outcome(outcome) when is_binary(outcome) and outcome != "", do: outcome
  defp parse_outcome(_), do: nil

  defp outcome_filter("any"), do: :any
  defp outcome_filter("none"), do: :none
  defp outcome_filter(label), do: label

  # A label from a link stays selectable even if no run carries it yet.
  defp outcome_options(labels, current) when current in [nil, "any", "none"], do: labels
  defp outcome_options(labels, current), do: if(current in labels, do: labels, else: labels ++ [current])

  defp outcome_color(outcome) do
    case Outcomes.tone(outcome) do
      :good -> "text-green-700 dark:text-green-400 border-green-300 dark:border-green-900"
      :bad -> "text-red-700 dark:text-red-400 border-red-300 dark:border-red-900"
      :neutral -> "text-gray-600 dark:text-gray-400 border-gray-300 dark:border-gray-700"
    end
  end

  defp subagent_name(%{subagent: %{name: name}}), do: name
  defp subagent_name(run), do: "subagent ##{run.subagent_id}"

  defp status_color("completed"), do: "bg-green-400"
  defp status_color("running"), do: "bg-blue-400 animate-pulse-dot"
  defp status_color("waiting"), do: "bg-amber-500 animate-pulse-dot"
  defp status_color("failed"), do: "bg-red-400"
  defp status_color(_), do: "bg-gray-400 dark:bg-gray-600"

  defp input_preview(%{input: %{"user_message" => msg}}) when is_binary(msg) and msg != "" do
    String.slice(msg, 0, 80)
  end

  defp input_preview(_), do: nil

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
