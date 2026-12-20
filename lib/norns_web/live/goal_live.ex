defmodule NornsWeb.GoalLive do
  @moduledoc """
  One goal (`Norns.Goals`): what the subagent is working toward, how far it
  has got, and every change along the way. People pause, resume or abandon
  it here; the subagent changes the rest through its built-ins.

  Live: it listens on the goal's topic, and on the Agent's run topic for the
  goal's runs.
  """

  use NornsWeb, :live_view

  import NornsWeb.GoalComponents

  alias Norns.{Agents, Goals}
  alias Norns.Runs

  @impl true
  def mount(%{"agent" => ref, "id" => id}, session, socket) do
    with {:ok, account} <- load_account(session),
         %{} = agent <- Agents.resolve(account.id, ref),
         {n, ""} <- Integer.parse(id),
         %{agent_id: agent_id} = goal when agent_id == agent.id <- Goals.get_goal(account.id, n) do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Norns.PubSub, "goal:#{goal.id}")
        Phoenix.PubSub.subscribe(Norns.PubSub, Runs.agent_topic(agent.id))
      end

      {:ok,
       socket
       |> assign(account: account, current_account: account, agent: agent, goal: goal, page_title: "#{goal.title} · #{agent.name}")
       |> load()}
    else
      _ -> {:ok, push_navigate(assign(socket, current_account: nil), to: "/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.crumbs>
      <:crumb navigate="/goals">goals</:crumb>
      <:crumb navigate={"/agents/#{@agent.slug}"}><%= @agent.slug %></:crumb>
      <:crumb>goal #<%= @goal.id %></:crumb>
    </.crumbs>

    <div class="flex flex-wrap items-center gap-x-3 gap-y-1 mb-1">
      <h1 class="page-title"><%= @goal.title %></h1>
      <NornsWeb.AgentLive.goal_status status={@goal.status} />
      <span class="ml-auto flex gap-2">
        <%= case @goal.status do %>
          <% "active" -> %>
            <button id="pause-goal" phx-click="set_status" phx-value-status="paused" class="text-xs border border-gray-300 dark:border-gray-700 text-gray-700 dark:text-gray-300 hover:border-gray-500 px-3 py-1 rounded">Pause</button>
            <button id="abandon-goal" phx-click="set_status" phx-value-status="abandoned" data-confirm="Abandon this goal? Its runs stop carrying it. You can reopen it later."
              class="text-xs border border-gray-300 dark:border-gray-700 text-gray-700 dark:text-gray-300 hover:border-gray-500 px-3 py-1 rounded">Abandon</button>
          <% "paused" -> %>
            <button id="resume-goal" phx-click="set_status" phx-value-status="active" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-1 rounded">Resume</button>
          <% _ -> %>
            <button id="reopen-goal" phx-click="set_status" phx-value-status="active" class="text-xs text-blue-600 hover:text-blue-700">Reopen</button>
        <% end %>
      </span>
    </div>
    <dl id="goal-facts" class="flex flex-wrap gap-x-8 gap-y-3 mt-3 mb-5 text-[13px]">
      <div>
        <dt class="stat-label">Subagent</dt>
        <dd><.link navigate={"/subagents/#{@goal.subagent_id}"} class="font-mono text-gray-900 dark:text-white hover:underline"><%= @subagent_name %></.link></dd>
      </div>
      <div>
        <dt class="stat-label">Started</dt>
        <dd class="text-gray-900 dark:text-white"><.local_time id="goal-started" at={@goal.started_at} format="date" /></dd>
      </div>
      <div :if={@goal.deadline}>
        <dt class="stat-label">Due</dt>
        <dd class="text-gray-900 dark:text-white">
          <.local_time id="goal-deadline" at={@goal.deadline} format="date" /><span class="text-gray-500"><%= days_left(@goal) %></span>
        </dd>
      </div>
      <div>
        <dt class="stat-label">Runs</dt>
        <dd class="text-gray-900 dark:text-white">
          <span class="font-mono"><%= @run_count %></span><span :if={@goal.fresh_runs} class="text-gray-500" title="Scheduled runs start from a fresh conversation"> · start fresh</span>
        </dd>
      </div>
      <div :if={@goal.review_cron}>
        <dt class="stat-label">Reviews</dt>
        <dd class="text-gray-900 dark:text-white" title={@goal.review_cron}><%= cron_label(@goal.review_cron) %><span :if={@goal.review_timezone} class="text-gray-500"> <%= @goal.review_timezone %></span></dd>
      </div>
      <div :if={@checker_name}>
        <dt class="stat-label">Checked by</dt>
        <dd class="font-mono text-gray-900 dark:text-white"><%= @checker_name %></dd>
      </div>
      <div :if={@goal.created_by} class="min-w-0">
        <dt class="stat-label">Set by</dt>
        <dd class="font-mono text-gray-900 dark:text-white [overflow-wrap:anywhere]"><%= @goal.created_by %></dd>
      </div>
    </dl>

    <div id="goal-public" class="flex flex-wrap items-center gap-x-3 gap-y-1 mb-4 text-xs">
      <%= if path = Goals.public_path(@goal) do %>
        <span class="text-green-700 dark:text-green-400">Public page on</span>
        <a href={path} target="_blank" class="text-blue-600 hover:text-blue-700 break-all"><%= path %></a>
        <button id="unpublish-goal" phx-click="set_public" phx-value-public="false" class="text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">turn off</button>
        <span class="text-gray-500">Shows tool arguments and results for: <%= Enum.join(["goal tools" | @goal.public_tools], ", ") %></span>
      <% else %>
        <button id="publish-goal" phx-click="set_public" phx-value-public="true"
          data-confirm="Anyone with the link will see this goal, its log, and its runs' model text and tool names. Tool arguments and results show only for the goal tools and the tools you list in public_tools."
          class="text-gray-500 hover:text-gray-700 dark:hover:text-gray-300">make a public page</button>
      <% end %>
    </div>

    <p class="text-sm text-gray-800 dark:text-gray-200 mb-2 whitespace-pre-wrap"><%= @goal.target %></p>
    <%= if @goal.done_when != [] do %>
      <div class="mb-6">
        <div class="stat-label mb-1">Done when</div>
        <ul class="list-disc pl-5 text-sm text-gray-700 dark:text-gray-300 space-y-0.5">
          <%= for check <- @goal.done_when do %><li><%= check %></li><% end %>
        </ul>
      </div>
    <% end %>

    <.report report={@report} />

    <div class="grid gap-4 lg:grid-cols-3 mb-8">
      <div class="lg:col-span-2">
        <%= if @goal.metric do %>
          <.metric_chart series={@series} metric={@goal.metric} started_at={@goal.started_at} deadline={@goal.deadline} target_days={@target_days} status={@status} />
        <% else %>
          <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3 text-xs text-gray-500 h-full">No metric on this goal.</div>
        <% end %>
      </div>
      <div id="goal-spend" class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
        <div class="stat-label mb-1">Spend</div>
        <div class="text-2xl font-semibold text-gray-900 dark:text-white">$<%= money(@spend.usd) %></div>
        <%= if @goal.budget_usd do %>
          <div class="text-xs text-gray-500 mb-2">of $<%= money(@goal.budget_usd) %> budget</div>
          <div class="h-1.5 rounded bg-gray-200 dark:bg-gray-800 overflow-hidden">
            <div class={["h-full", if(@budget_pct >= 80, do: "bg-red-500", else: "bg-blue-500")]} style={"width: #{min(@budget_pct, 100)}%"}></div>
          </div>
        <% else %>
          <div class="text-xs text-gray-500">No budget set.</div>
        <% end %>
        <%= if @spend.unpriced != [] do %>
          <div class="text-xs text-yellow-700 dark:text-yellow-400 mt-2">Some models have no price and are not counted.</div>
        <% end %>
      </div>
    </div>

    <div id="goal-note" class="mb-8">
      <h2 class="section-title">
        Status note <%= if @goal.note_version > 0 do %><span class="font-normal text-xs text-gray-500">v<%= @goal.note_version %></span><% end %>
      </h2>
      <%= if @goal.status_note do %>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 text-sm text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words"><%= @goal.status_note %></div>
      <% else %>
        <p class="text-xs text-gray-500">The subagent hasn't written one yet.</p>
      <% end %>
    </div>

    <%= if @review do %>
      <div id="goal-review" class="mb-8">
        <h2 class="section-title">
          Latest review <span class="font-normal text-xs text-gray-500"><.local_time id="goal-review-at" at={@review.inserted_at} format="date" /></span>
        </h2>
        <div class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 text-sm text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words"><%= @review.data["text"] %></div>
      </div>
    <% end %>

    <div class="mb-8">
      <h2 class="section-title">
        Milestones
        <span class="font-normal text-xs text-gray-500"><%= Enum.count(@goal.milestones, &(&1.status == "done")) %> of <%= Enum.count(@goal.milestones, &(&1.status != "dropped")) %> done</span>
      </h2>
      <.milestones milestones={@goal.milestones} run_link={&"/runs/#{&1}"} can_decide={true} />
    </div>

    <div class="mb-8">
      <h2 class="section-title">Log</h2>
      <.log entries={@entries} run_link={&"/runs/#{&1}"} />
    </div>

    <div id="goal-runs">
      <h2 class="section-title">Recent runs</h2>
      <div class="space-y-1">
        <%= for run <- @runs do %>
          <.link navigate={"/runs/#{run.id}"} class="flex flex-wrap items-center gap-x-3 gap-y-0.5 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2 hover:border-gray-300 dark:hover:border-gray-700">
            <span class="font-mono text-sm text-gray-900 dark:text-white">Run #<%= run.id %></span>
            <span class="text-xs text-gray-500"><%= run.status %> · <%= run.trigger_type %></span>
            <span class="ml-auto text-xs text-gray-500"><.local_time id={"goal-run-#{run.id}-at"} at={run.inserted_at} /></span>
          </.link>
        <% end %>
      </div>
      <%= if @runs == [] do %><p class="text-xs text-gray-500">No runs yet.</p><% end %>
    </div>
    """
  end

  @impl true
  def handle_event("set_status", %{"status" => status}, socket) do
    case Goals.update_goal(socket.assigns.goal, %{"status" => status}, "dashboard") do
      {:ok, goal} -> {:noreply, socket |> assign(goal: goal) |> load()}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not change the goal's status.")}
    end
  end

  def handle_event("set_public", %{"public" => public}, socket) do
    {:ok, goal} = Goals.update_goal(socket.assigns.goal, %{"public" => public == "true"}, "dashboard")
    {:noreply, socket |> assign(goal: goal) |> load()}
  end

  def handle_event("decide", %{"id" => id, "approve" => approve}, socket) do
    case Goals.decide_milestone(socket.assigns.goal, id, approve == "true", "dashboard") do
      {:ok, goal} -> {:noreply, socket |> assign(goal: goal) |> load()}
      {:error, reason} -> {:noreply, put_flash(socket, :error, to_string(reason))}
    end
  end

  @impl true
  def handle_info({:goal_updated, _}, socket), do: {:noreply, load(socket)}
  def handle_info({:run_activity, _}, socket), do: {:noreply, socket}
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp load(socket) do
    goal = Goals.reload(socket.assigns.goal)
    spend = Goals.spend(goal)

    budget_pct =
      if goal.budget_usd,
        do: spend.usd |> Decimal.div(goal.budget_usd) |> Decimal.mult(100) |> Decimal.round(0) |> Decimal.to_integer(),
        else: 0

    assign(socket,
      goal: goal,
      subagent_name: subagent_name(goal.subagent_id),
      checker_name: goal.checker_subagent_id && subagent_name(goal.checker_subagent_id),
      series: Goals.metric_series(goal),
      target_days: Goals.target_days(goal),
      status: Goals.metric_status(goal),
      entries: Goals.entries(goal, limit: 100),
      review: goal |> Goals.entries(kind: "review", limit: 1) |> List.first(),
      report: goal |> Goals.entries(kind: "report", limit: 1) |> List.first(),
      runs: Goals.runs(goal, limit: 20),
      run_count: Goals.run_count(goal),
      spend: spend,
      budget_pct: budget_pct
    )
  end

  defp subagent_name(id) do
    case Norns.Repo.get(Norns.Subagents.Subagent, id) do
      %{name: name} -> name
      _ -> "subagent #{id}"
    end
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

  # A review schedule in words for the common shapes (daily or one weekday at
  # a fixed time); anything else shows as the cron expression.
  @weekdays ~w(Sundays Mondays Tuesdays Wednesdays Thursdays Fridays Saturdays)

  defp cron_label(cron) do
    with [m, h, "*", "*", dow] <- String.split(cron),
         {m, ""} when m in 0..59 <- Integer.parse(m),
         {h, ""} when h in 0..23 <- Integer.parse(h),
         {:ok, days} <- cron_days(dow) do
      "#{days} #{h}:#{String.pad_leading(to_string(m), 2, "0")}"
    else
      _ -> Phoenix.HTML.raw("<code>#{Phoenix.HTML.html_escape(cron) |> Phoenix.HTML.safe_to_string()}</code>")
    end
  end

  defp cron_days("*"), do: {:ok, "Daily"}
  defp cron_days("1-5"), do: {:ok, "Weekdays"}

  defp cron_days(dow) do
    case Integer.parse(dow) do
      {d, ""} when d in 0..7 -> {:ok, Enum.at(@weekdays, rem(d, 7))}
      _ -> :error
    end
  end

  defp money(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)

  defp load_account(%{"account_id" => account_id}) do
    {:ok, Norns.Accounts.get_account!(account_id)}
  rescue
    _ -> :error
  end

  defp load_account(_), do: :error
end
