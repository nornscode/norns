defmodule NornsWeb.PublicGoalLive do
  @moduledoc """
  A goal's public page (`/g/:token`), for anyone with the link: the goal,
  the metric over time, spend against budget, the status note and latest
  review, milestones, the log, and its runs (`/g/:token/runs/:id`).

  What it leaves out: who set the goal, the Agent's other work, and what
  people said to the subagent. A run shows the model's text and the name of
  every tool it called; arguments and results only for the goal built-ins
  and the tools listed in the goal's `public_tools`.
  """

  use NornsWeb, :live_view

  import NornsWeb.GoalComponents

  alias Norns.{Goals, Repo, Runs}
  alias Norns.Runs.Run

  # Runs that start from a schedule or an event carry the goal's own words;
  # anything else may be a person's message.
  @public_inputs ~w(schedule event)

  @impl true
  def mount(%{"token" => token} = params, _session, socket) do
    case Goals.get_public_goal(token) do
      nil ->
        {:ok, assign(socket, goal: nil, page_title: "Not found"), layout: {NornsWeb.Layouts, :public}}

      goal ->
        if connected?(socket), do: Phoenix.PubSub.subscribe(Norns.PubSub, "goal:#{goal.id}")

        {:ok,
         socket
         |> assign(goal: goal, token: token, page_title: goal.title, run_id: params["id"])
         |> load(), layout: {NornsWeb.Layouts, :public}}
    end
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, socket |> assign(run_id: params["id"]) |> load_run()}

  @impl true
  def render(%{goal: nil} = assigns) do
    ~H"""
    <p class="text-sm text-gray-500">This page doesn't exist or is no longer public.</p>
    """
  end

  def render(%{run: %Run{}} = assigns) do
    ~H"""
    <div class="mb-6 text-xs text-gray-500">
      <.link patch={"/g/#{@token}"} class="hover:text-gray-700 dark:hover:text-gray-400">&larr; <%= @goal.title %></.link>
    </div>
    <h1 class="text-xl font-bold text-gray-900 dark:text-white mb-1">Run #<%= @run.id %></h1>
    <p class="text-xs text-gray-500 mb-6">
      <%= @run.status %> · started <.local_time id="run-at" at={@run.inserted_at} />
    </p>

    <ol id="public-run" class="space-y-2">
      <%= for {item, i} <- Enum.with_index(@items) do %>
        <li id={"item-#{i}"} class={["rounded px-3 py-2 border", item_class(item.kind)]}>
          <div class="text-[11px] uppercase tracking-wide text-gray-500 mb-1"><%= item.label %></div>
          <%= if item.text do %>
            <div class="text-sm text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words"><%= item.text %></div>
          <% end %>
        </li>
      <% end %>
    </ol>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1 mb-1">
      <h1 class="text-xl sm:text-2xl font-bold text-gray-900 dark:text-white"><%= @goal.title %></h1>
      <NornsWeb.AgentLive.goal_status status={@goal.status} />
      <span class="w-1.5 h-1.5 rounded-full bg-green-500 animate-pulse-dot" :if={@goal.status == "active"} title="live"></span>
    </div>
    <p class="text-xs text-gray-500 mb-4">
      Started <.local_time id="goal-started" at={@goal.started_at} format="date" />
      <%= if @goal.deadline do %>· deadline <.local_time id="goal-deadline" at={@goal.deadline} format="date" /><% end %>
      · <%= @run_count %> <%= if @run_count == 1, do: "run", else: "runs" %>
    </p>

    <p class="text-sm text-gray-800 dark:text-gray-200 mb-2 whitespace-pre-wrap"><%= @goal.target %></p>
    <%= if @goal.done_when != [] do %>
      <ul class="list-disc pl-5 text-sm text-gray-700 dark:text-gray-300 space-y-0.5 mb-6">
        <%= for check <- @goal.done_when do %><li><%= check %></li><% end %>
      </ul>
    <% end %>

    <div class="grid gap-4 sm:grid-cols-3 mb-8">
      <div class="sm:col-span-2">
        <%= if @goal.metric do %>
          <.metric_chart series={@series} metric={@goal.metric} started_at={@goal.started_at} deadline={@goal.deadline} />
        <% end %>
      </div>
      <div id="goal-spend" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="text-xs text-gray-500 mb-1">Model spend</div>
        <div class="text-2xl font-semibold text-gray-900 dark:text-white">$<%= money(@spend) %></div>
        <%= if @goal.budget_usd do %>
          <div class="text-xs text-gray-500">of a $<%= money(@goal.budget_usd) %> budget</div>
        <% end %>
      </div>
    </div>

    <div id="goal-note" class="mb-8">
      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Where it stands</h2>
      <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 text-sm text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words"><%= @goal.status_note || "No note yet." %></div>
    </div>

    <%= if @review do %>
      <div id="goal-review" class="mb-8">
        <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">
          Latest review <span class="font-normal text-xs text-gray-500"><.local_time id="goal-review-at" at={@review.inserted_at} format="date" /></span>
        </h2>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 text-sm text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words"><%= @review.data["text"] %></div>
      </div>
    <% end %>

    <div class="mb-8">
      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Milestones</h2>
      <.milestones milestones={@goal.milestones} run_link={&"/g/#{@token}/runs/#{&1}"} />
    </div>

    <div class="mb-8">
      <h2 class="text-sm font-bold text-gray-600 dark:text-gray-400 mb-2">Log</h2>
      <.log entries={@entries} run_link={&"/g/#{@token}/runs/#{&1}"} />
    </div>
    """
  end

  @impl true
  def handle_info({:goal_updated, _}, socket), do: {:noreply, socket |> load() |> load_run()}
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp load(%{assigns: %{goal: nil}} = socket), do: socket

  defp load(socket) do
    goal = Goals.reload(socket.assigns.goal)

    if goal.public_token != socket.assigns.token do
      assign(socket, goal: nil, run: nil)
    else
      assign(socket,
        goal: %{goal | milestones: Enum.map(goal.milestones, &%{&1 | approved_by: nil})},
        series: Goals.metric_series(goal),
        spend: Goals.spend(goal).usd,
        run_count: Goals.run_count(goal),
        review: goal |> Goals.entries(kind: "review", limit: 1) |> List.first(),
        # Who changed it is the owner's business.
        entries: goal |> Goals.entries(limit: 100) |> Enum.map(&%{&1 | by: nil})
      )
    end
  end

  defp load_run(%{assigns: %{goal: nil}} = socket), do: assign(socket, run: nil)
  defp load_run(%{assigns: %{run_id: nil}} = socket), do: assign(socket, run: nil)

  defp load_run(%{assigns: %{goal: goal, run_id: id}} = socket) do
    with {n, ""} <- Integer.parse(id),
         %Run{goal_id: goal_id} = run when goal_id == goal.id <- Repo.get(Run, n) do
      assign(socket, run: run, items: items(run, goal), page_title: "Run ##{run.id} · #{goal.title}")
    else
      _ -> assign(socket, run: nil)
    end
  end

  @doc false
  # The run as the public sees it: one item per thing that happened.
  def items(%Run{} = run, goal) do
    shown = MapSet.new(goal.public_tools ++ Goals.builtin_names())

    input =
      if run.trigger_type in @public_inputs,
        do: %{kind: :input, label: "Started by #{run.trigger_type}", text: run.input["user_message"]},
        else: %{kind: :input, label: "Started by a message", text: nil}

    events =
      run.id
      |> Runs.list_events()
      |> Enum.flat_map(fn e -> event_items(e, shown) end)

    [input | events]
  end

  defp event_items(%{event_type: "llm_response", payload: p}, _shown) do
    case text_of(p["content"]) do
      "" -> []
      text -> [%{kind: :model, label: "Model", text: text}]
    end
  end

  defp event_items(%{event_type: "tool_call", payload: p}, shown) do
    if MapSet.member?(shown, p["name"]),
      do: [%{kind: :tool, label: "Tool call: #{p["name"]}", text: Jason.encode!(p["arguments"] || %{}, pretty: true)}],
      else: [%{kind: :tool, label: "Tool call: #{p["name"]}", text: nil}]
  end

  defp event_items(%{event_type: "tool_result", payload: p}, shown) do
    if MapSet.member?(shown, p["name"]) do
      text = if p["data"] && p["data"] != %{}, do: Jason.encode!(p["data"], pretty: true), else: text_of(p["content"])
      [%{kind: :result, label: "Result: #{p["name"]}#{if p["is_error"], do: " (error)"}", text: String.slice(text, 0, 4_000)}]
    else
      [%{kind: :result, label: "Result: #{p["name"]} (not shown)", text: nil}]
    end
  end

  defp event_items(%{event_type: "run_failed", payload: p}, _shown),
    do: [%{kind: :error, label: "Failed", text: text_of(p["error"])}]

  defp event_items(_event, _shown), do: []

  defp text_of(nil), do: ""
  defp text_of(s) when is_binary(s), do: s

  defp text_of(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(&(is_map(&1) and &1["type"] == "text"))
    |> Enum.map_join("\n", & &1["text"])
  end

  defp text_of(%{"text" => t}) when is_binary(t), do: t
  defp text_of(other), do: inspect(other)

  defp item_class(:model), do: "bg-white dark:bg-gray-950 border-gray-200 dark:border-gray-800"
  defp item_class(:error), do: "bg-red-50 dark:bg-red-900/20 border-red-200 dark:border-red-900"
  defp item_class(_), do: "bg-gray-50 dark:bg-gray-900 border-gray-200 dark:border-gray-800"

  defp money(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)
end
