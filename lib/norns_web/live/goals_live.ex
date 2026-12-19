defmodule NornsWeb.GoalsLive do
  @moduledoc """
  Every goal in the account, across Agents: open ones first, each with its
  metric against the target, spend against the budget, milestones and
  deadline. A goal links to its own page (`NornsWeb.GoalLive`).

  Live: it listens on each Agent's goals topic.
  """

  use NornsWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Norns.{Agents, Goals}
  alias Norns.Goals.Goal
  alias NornsWeb.AgentLive

  @impl true
  def mount(_params, session, socket) do
    socket = assign(socket, page_title: "Goals")

    case load_account(session) do
      {:ok, account} ->
        agents = Agents.list_all_agents(account.id)

        if connected?(socket) do
          for agent <- agents, do: Phoenix.PubSub.subscribe(Norns.PubSub, "goals:#{agent.id}")
        end

        {:ok,
         socket
         |> assign(account: account, current_account: account, agents: Map.new(agents, &{&1.id, &1}))
         |> load()}

      :error ->
        {:ok, assign(socket, account: nil, current_account: nil)}
    end
  end

  @impl true
  def handle_info(_msg, %{assigns: %{account: nil}} = socket), do: {:noreply, socket}
  def handle_info(_msg, socket), do: {:noreply, load(socket)}

  defp load(socket) do
    account = socket.assigns.account
    {open, finished} = account.id |> Goals.list_goals(limit: 200) |> Enum.split_with(&Goal.open?/1)
    goals = open ++ finished
    subagent_ids = goals |> Enum.map(& &1.subagent_id) |> Enum.uniq()

    names =
      Norns.Repo.all(from s in Norns.Subagents.Subagent, where: s.id in ^subagent_ids, select: {s.id, s.name})
      |> Map.new()

    assign(socket,
      open: open,
      finished: finished,
      subagent_names: names,
      spend: Map.new(goals, &{&1.id, Goals.spend(&1).usd}),
      statuses: Map.new(goals, &{&1.id, Goals.metric_status(&1)})
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <%= if @account == nil do %>
      <div class="mt-20 text-center text-gray-500">
        <p class="text-lg mb-2">Not authenticated</p>
      </div>
    <% else %>
      <div class="mb-6">
        <h1 class="page-title">Goals</h1>
        <p class="text-xs text-gray-500 mt-1">What each Agent's subagents are working toward over many runs.</p>
      </div>

      <%= if @open == [] and @finished == [] do %>
        <p id="goals-empty" class="text-xs text-gray-500">
          No goals yet. A subagent gets one through the API (<code>POST /api/v2/goals</code>) or the MCP <code>create_goal</code> tool.
        </p>
      <% end %>

      <div :if={@open != []} id="goals-open" class="grid gap-3 md:grid-cols-2 mb-8">
        <.goal_card :for={goal <- @open} goal={goal} agent={@agents[goal.agent_id]} subagent={@subagent_names[goal.subagent_id]} spend={@spend[goal.id]} status={@statuses[goal.id]} />
      </div>

      <div :if={@finished != []} id="goals-finished">
        <h2 class="section-title">Finished</h2>
        <div class="grid gap-3 md:grid-cols-2">
          <.goal_card :for={goal <- @finished} goal={goal} agent={@agents[goal.agent_id]} subagent={@subagent_names[goal.subagent_id]} spend={@spend[goal.id]} status={@statuses[goal.id]} />
        </div>
      </div>
    <% end %>
    """
  end

  attr :goal, :map, required: true
  attr :agent, :map, required: true
  attr :subagent, :string, default: nil
  attr :spend, :any, required: true
  attr :status, :map, default: nil

  defp goal_card(assigns) do
    goal = assigns.goal
    status = assigns.status || %{}
    assigns = assign(assigns, hold: status[:hold], within: status[:within], periods: status[:periods], pace: status[:pace])

    assigns =
      assign(assigns,
        done: Enum.count(goal.milestones, &(&1.status == "done")),
        counted: Enum.count(goal.milestones, &(&1.status != "dropped")),
        waiting: Enum.count(goal.milestones, &(&1.status == "awaiting_approval")),
        metric_pct: metric_pct(goal),
        budget_pct: budget_pct(goal, assigns.spend)
      )

    ~H"""
    <.link navigate={"/agents/#{@agent.slug}/goals/#{@goal.id}"} id={"goal-#{@goal.id}"}
      class="block bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3 hover:border-gray-300 dark:hover:border-gray-700">
      <div class="flex items-start gap-2 mb-1">
        <span class="text-sm font-medium text-gray-900 dark:text-white min-w-0 break-words"><%= @goal.title %></span>
        <span class="ml-auto shrink-0"><AgentLive.goal_status status={@goal.status} /></span>
      </div>
      <div class="text-xs text-gray-500 mb-3">
        <%= @agent.name %><%= if @subagent, do: " · #{@subagent}" %>
        <%= if @goal.deadline do %>
          · due <.local_time id={"goal-#{@goal.id}-due"} at={@goal.deadline} format="date" /><%= days_left(@goal) %>
        <% end %>
      </div>

      <div class="grid grid-cols-2 gap-3 text-xs">
        <div>
          <%= if @goal.metric do %>
            <div class="stat-label truncate"><%= @goal.metric["name"] %></div>
            <%= if @hold do %>
            <div id={"goal-#{@goal.id}-hold"} class="text-gray-900 dark:text-white">
              <span class="font-semibold"><%= NornsWeb.GoalComponents.hold_text(@hold, @goal.metric, @goal.metric_value) %></span>
            </div>
            <NornsWeb.GoalComponents.hold_squares hold={@hold} id={"goal-#{@goal.id}-squares"} class="mt-1.5" />
            <% end %>
            <%= if @within do %>
            <div id={"goal-#{@goal.id}-within"} class="text-gray-900 dark:text-white">
              <span class="stat-value !text-base font-semibold"><%= AgentLive.fmt_value(@goal.metric_value) %></span>
              <span class="text-gray-500"> · <%= NornsWeb.GoalComponents.within_text(@within) %></span>
            </div>
            <NornsWeb.GoalComponents.day_squares days={@within.recent} today={@within.today} id={"goal-#{@goal.id}-squares"} class="mt-1.5" />
            <% end %>
            <%= if @periods do %>
            <div id={"goal-#{@goal.id}-rate"} class="text-gray-900 dark:text-white">
              <span class="font-semibold"><%= NornsWeb.GoalComponents.rate_text(@periods, @goal.metric) %></span>
            </div>
            <NornsWeb.GoalComponents.day_squares days={@periods |> Enum.drop(-1) |> Enum.map(& &1.met)} today={match?([_ | _], @periods) and List.last(@periods).met} id={"goal-#{@goal.id}-squares"} class="mt-1.5" />
            <% end %>
            <%= if is_nil(@hold) and is_nil(@within) and is_nil(@periods) do %>
            <div class="text-gray-900 dark:text-white">
              <span class="stat-value !text-base font-semibold"><%= AgentLive.fmt_value(@goal.metric_value) %></span>
              <%= cond do %>
                <% is_number(@goal.metric["start"]) -> %><span class="text-gray-500"> from <%= AgentLive.fmt_value(@goal.metric["start"]) %>, target <%= AgentLive.fmt_value(@goal.metric["target"]) %></span>
                <% @goal.metric["target"] -> %><span class="text-gray-500"> / <%= AgentLive.fmt_value(@goal.metric["target"]) %></span>
                <% true -> %>
              <% end %>
            </div>
            <.bar :if={@metric_pct} pct={@metric_pct} color="bg-green-500" />
            <% end %>
            <div :if={@pace && not NornsWeb.GoalComponents.holding?(@hold)} id={"goal-#{@goal.id}-pace"} class={["mt-1", NornsWeb.GoalComponents.pace_class(@pace)]}><%= NornsWeb.GoalComponents.pace_text(@pace) %></div>
          <% else %>
            <div class="text-gray-500">No metric</div>
          <% end %>
        </div>
        <div>
          <div class="stat-label">Spend</div>
          <div class="text-gray-900 dark:text-white">
            <span class="stat-value !text-base font-semibold">$<%= money(@spend) %></span>
            <%= if @goal.budget_usd do %><span class="text-gray-500"> / $<%= money(@goal.budget_usd) %></span><% end %>
          </div>
          <.bar :if={@budget_pct} pct={@budget_pct} color={if @budget_pct >= 80, do: "bg-red-500", else: "bg-blue-500"} />
        </div>
      </div>

      <div class="flex flex-wrap gap-x-3 mt-3 text-xs text-gray-500">
        <span><%= @done %>/<%= @counted %> milestones</span>
        <span :if={@waiting > 0} class="text-yellow-700 dark:text-yellow-400"><%= @waiting %> awaiting your approval</span>
      </div>
    </.link>
    """
  end

  attr :pct, :integer, required: true
  attr :color, :string, required: true

  defp bar(assigns) do
    ~H"""
    <div class="h-1.5 mt-1 rounded bg-gray-200 dark:bg-gray-800 overflow-hidden">
      <div class={["h-full", @color]} style={"width: #{min(@pct, 100)}%"}></div>
    </div>
    """
  end

  # How far the metric is toward its target: from its start when it names
  # one, else from zero for an "up" metric. A "down" metric with no start
  # has no fair bar.
  defp metric_pct(%{metric: %{"start" => start} = metric, metric_value: value}) when is_number(start) do
    case NornsWeb.GoalComponents.progress(metric, value) do
      nil -> nil
      share -> round(max(min(share, 1), 0) * 100)
    end
  end

  defp metric_pct(%{metric: %{"target" => target} = metric, metric_value: value})
       when is_number(target) and target > 0 and is_number(value) do
    if Map.get(metric, "direction", "up") == "up", do: round(max(value, 0) / target * 100)
  end

  defp metric_pct(_), do: nil

  defp budget_pct(%{budget_usd: nil}, _spend), do: nil

  defp budget_pct(%{budget_usd: budget}, spend) do
    if Decimal.gt?(budget, 0),
      do: spend |> Decimal.div(budget) |> Decimal.mult(100) |> Decimal.round(0) |> Decimal.to_integer()
  end

  defp days_left(%{deadline: deadline, status: status}) when status in ["active", "paused"] do
    days = DateTime.diff(deadline, DateTime.utc_now(), :second) / 86_400

    cond do
      days < 0 -> " (past due)"
      days < 1 -> " (less than a day left)"
      true -> " (#{trunc(days)} days left)"
    end
  end

  defp days_left(_), do: ""

  defp money(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
