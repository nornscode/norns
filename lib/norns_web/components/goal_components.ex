defmodule NornsWeb.GoalComponents do
  @moduledoc """
  The parts of a goal's page (`Norns.Goals`): the metric over time, the
  milestones, the status note and the log. Shared by the dashboard's goal
  page and, later, the public one.
  """
  use Phoenix.Component

  import NornsWeb.Time

  alias NornsWeb.AgentLive

  attr :hold, :map, required: true
  attr :id, :string, required: true
  attr :class, :string, default: nil

  @doc """
  One square per day the goal must hold its target: green for each finished
  day of the current run, an outlined square for today while it is at the
  target, grey for the days still to go.
  """
  def hold_squares(assigns) do
    ~H"""
    <div id={@id} class={["flex gap-0.5", @class]} title={"#{@hold.days} of #{@hold.hold_days} days"}>
      <%= for i <- 1..@hold.hold_days do %>
        <span class={[
          "h-2.5 flex-1 max-w-4 rounded-sm",
          cond do
            i <= @hold.days -> "bg-green-500"
            i == @hold.days + 1 and @hold.today -> "border border-green-500"
            true -> "bg-gray-200 dark:bg-gray-800"
          end
        ]} data-day={if i <= @hold.days, do: "held", else: if(i == @hold.days + 1 and @hold.today, do: "today", else: "to-go")}></span>
      <% end %>
    </div>
    """
  end

  @doc "Whether a hold_days goal has reached its target at least once, so it shows days instead of the countdown."
  def holding?(%{days: days, today: today}), do: days > 0 or today
  def holding?(_), do: false

  @doc ~S|"At 0, day 3 of 15", or "2 of 15 days, above 0 now" when today broke the run.|
  def hold_text(%{days: days, today: today, hold_days: hold_days, best: best}, metric, current \\ nil) do
    target = AgentLive.fmt_value(metric["target"])

    main =
      cond do
        days == 0 and not today and is_number(current) -> "#{AgentLive.fmt_value(current)} to go, then #{hold_days} days at #{target}"
        days == 0 and not today -> "#{hold_days} days at #{target} to go"
        days >= hold_days -> "Held #{target} for #{hold_days} days"
        today -> "At #{target}, day #{days + 1} of #{hold_days}"
        true -> "#{days} of #{hold_days} days, not at #{target} now"
      end

    if best > days, do: main <> " · best #{best}", else: main
  end

  attr :series, :list, required: true, doc: "[%{at: DateTime, value: number}], oldest first"
  attr :metric, :map, required: true
  attr :started_at, :any, default: nil
  attr :deadline, :any, default: nil
  attr :id, :string, default: "goal-metric"
  attr :target_days, :list, default: [], doc: "`Norns.Goals.target_days/1`: days that ended at the target, shaded green"
  attr :hold, :map, default: nil, doc: "`Norns.Goals.hold/1`, for a metric with hold_days"

  # A line of the metric's readings since the goal began, with the target as
  # a dashed line and each day that ended at the target shaded green. Time
  # runs from the goal's start to its deadline; the time still left is shaded
  # and labelled, and for a hold_days metric a dotted line marks the last day
  # a full run can still start. When a falling metric has dropped more than 10x
  # (a count falling from 1,922 toward 0), the scale is logarithmic, so the
  # last stretch near the target stays as readable as the first big drop.
  def metric_chart(assigns) do
    assigns = assign(assigns, chart: chart(assigns), current: assigns.series |> List.last() |> then(&(&1 && &1.value)))

    ~H"""
    <div id={@id} class="bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded p-3">
      <div class="flex flex-wrap items-baseline gap-x-3 mb-2">
        <span class="text-xs text-gray-500"><%= @metric["name"] %><%= if @metric["unit"], do: " (#{@metric["unit"]})" %></span>
        <span class="text-2xl font-semibold text-gray-900 dark:text-white"><%= AgentLive.fmt_value(@current) %></span>
        <%= if @metric["target"] do %>
          <span class="text-xs text-gray-500">target <%= target_text(@metric) %></span>
        <% end %>
        <%= if @hold do %>
          <span id={"#{@id}-hold"} class={["text-xs", if(holding?(@hold), do: "text-green-700 dark:text-green-400", else: "text-gray-500")]}><%= hold_text(@hold, @metric, @current) %></span>
        <% end %>
        <%= if is_number(@metric["start"]) and @hold == nil do %>
          <span id={"#{@id}-start"} class="text-xs text-gray-500">from <%= AgentLive.fmt_value(@metric["start"]) %><%= progress_text(@metric, @current) %></span>
        <% end %>
        <%= if @target_days != [] and @hold == nil do %>
          <span id={"#{@id}-days"} class="text-xs text-green-600 dark:text-green-400"><%= length(@target_days) %> <%= if length(@target_days) == 1, do: "day", else: "days" %> at target</span>
        <% end %>
        <span class="ml-auto text-xs text-gray-500"><%= length(@series) %> <%= if length(@series) == 1, do: "reading", else: "readings" %></span>
      </div>
      <.hold_squares :if={@hold} hold={@hold} id={"#{@id}-squares"} class="mb-2" />
      <%= if @chart do %>
        <svg viewBox="0 0 600 160" class="w-full h-auto" role="img" aria-label={"#{@metric["name"]} over time"}>
          <%= if @chart.left do %>
            <rect x={@chart.left.x} y="15" width={595 - @chart.left.x} height="125" class="fill-gray-400 dark:fill-gray-600" fill-opacity="0.08" data-role="time-left" />
            <line x1={@chart.left.x} y1="15" x2={@chart.left.x} y2="140" class="stroke-gray-400 dark:stroke-gray-600" stroke-width="1" />
            <text x={if @chart.left.x > 470, do: @chart.left.x - 4, else: @chart.left.x + 4} y="26" text-anchor={if @chart.left.x > 470, do: "end", else: "start"} class="fill-gray-500 text-[10px]" data-role="days-left"><%= @chart.left.days %> <%= if @chart.left.days == 1, do: "day", else: "days" %> left</text>
          <% end %>
          <%= if @chart.last_start do %>
            <line x1={@chart.last_start.x} y1="15" x2={@chart.last_start.x} y2="140" class="stroke-amber-500" stroke-width="1" stroke-dasharray="2 3" data-role="last-start" />
            <text x={@chart.last_start.x - 4} y="38" text-anchor="end" class="fill-amber-600 dark:fill-amber-400 text-[10px]">last day to start a <%= @chart.last_start.days %>-day run</text>
          <% end %>
          <%= for {x, w} <- @chart.bands do %>
            <rect x={x} y="15" width={w} height="125" class="fill-green-500" fill-opacity="0.18" data-role="target-day" />
          <% end %>
          <line x1="40" y1="140" x2="595" y2="140" class="stroke-gray-300 dark:stroke-gray-700" stroke-width="1" />
          <%= for {v, gy} <- @chart.ticks do %>
            <line :if={gy > 16 and gy < 139} x1="40" y1={gy} x2="595" y2={gy} class="stroke-gray-200 dark:stroke-gray-800" stroke-width="1" data-role="grid" />
            <text x="36" y={gy + 4} text-anchor="end" class="fill-gray-500 text-[10px]"><%= AgentLive.fmt_value(v) %></text>
          <% end %>
          <%= if @chart.target_y do %>
            <line x1="40" y1={@chart.target_y} x2="595" y2={@chart.target_y} class="stroke-green-500" stroke-width="1" stroke-dasharray="4 4" />
            <text x="595" y={@chart.target_y - 4} text-anchor="end" class="fill-green-600 dark:fill-green-400 text-[10px]">target</text>
          <% end %>
          <polyline points={@chart.points} fill="none" class="stroke-blue-500" stroke-width="2" vector-effect="non-scaling-stroke" />
          <%= if @chart.start do %>
            <circle cx={elem(@chart.start, 0)} cy={elem(@chart.start, 1)} r="3" class="fill-white dark:fill-gray-900 stroke-blue-500" stroke-width="1.5" data-role="start" />
          <% end %>
          <%= for {x, y} <- @chart.dots do %>
            <circle cx={x} cy={y} r="2.5" class="fill-blue-500" />
          <% end %>
        </svg>
        <div class="flex justify-between text-[11px] text-gray-500 pl-10">
          <span><.local_time id={"#{@id}-from"} at={@chart.from} format="date" /></span>
          <span><%= if @chart.left, do: "due " %><.local_time id={"#{@id}-to"} at={@chart.to} format="date" /></span>
        </div>
      <% else %>
        <p class="text-xs text-gray-500">No readings yet. The subagent records them with goal_update.</p>
      <% end %>
    </div>
    """
  end

  defp chart(assigns) do
    start = if is_number(assigns.metric["start"]), do: assigns.metric["start"]

    if assigns.series == [] and (is_nil(start) or is_nil(assigns.started_at)),
      do: nil,
      else: chart(assigns, start)
  end

  # `start`: where the metric stood when the goal began (the metric's
  # "start"), drawn as the line's first point at the goal's start.
  defp chart(%{series: series, metric: metric} = assigns, start) do
    values = Enum.map(series, & &1.value) ++ List.wrap(start)
    target = metric["target"]
    lo = Enum.min([0 | values])
    hi = Enum.max(values ++ List.wrap(target))
    hi = if hi == lo, do: lo + 1, else: hi
    smallest = series |> Enum.map(& &1.value) |> Enum.min(fn -> hi end)
    log? = metric["direction"] == "down" and lo == 0 and hi >= 10 * max(smallest, 1)

    from = assigns.started_at || hd(series).at
    now = Map.get(assigns, :now) || DateTime.utc_now()
    deadline = assigns.deadline
    to = latest([deadline, DateTime.add(from, 86_400), now | Enum.map(series, & &1.at)])
    span = max(DateTime.diff(to, from), 1)

    x = fn at -> 40 + 555 * min(max(DateTime.diff(at, from), 0), span) / span end

    y =
      if log?,
        do: fn v -> 140 - 125 * :math.log10(max(v, 0) + 1) / :math.log10(hi + 1) end,
        else: fn v -> 140 - 125 * (v - lo) / (hi - lo) end

    ticks =
      if log?,
        do: Enum.uniq([0 | Enum.take_while(Stream.iterate(10, &(&1 * 10)), &(&1 * 3 < hi))] ++ [hi]),
        else: [lo, hi]

    ticks = Enum.map(ticks, &{&1, Float.round(y.(&1) / 1, 1)})

    dots = Enum.map(series, &{Float.round(x.(&1.at) / 1, 1), Float.round(y.(&1.value) / 1, 1)})
    start_dot = start && {Float.round(x.(from) / 1, 1), Float.round(y.(start) / 1, 1)}

    bands =
      for %{from: day_from, to: day_to} <- assigns.target_days,
          x1 = x.(day_from),
          x2 = x.(day_to),
          x2 > x1,
          do: {Float.round(x1 / 1, 1), Float.round(max(x2 - x1, 1.5) / 1, 1)}

    left =
      if deadline && DateTime.compare(deadline, now) == :gt,
        do: %{x: Float.round(x.(now) / 1, 1), days: ceil(DateTime.diff(deadline, now) / 86_400)}

    hold_days = metric["hold_days"]

    last_start =
      with true <- is_integer(hold_days) and deadline != nil,
           at = DateTime.add(deadline, -hold_days * 86_400),
           :gt <- DateTime.compare(at, from) do
        %{x: Float.round(x.(at) / 1, 1), days: hold_days}
      else
        _ -> nil
      end

    %{
      left: left,
      last_start: last_start,
      points: Enum.map_join(List.wrap(start_dot) ++ dots, " ", fn {a, b} -> "#{a},#{b}" end),
      dots: dots,
      start: start_dot,
      bands: bands,
      target_y: target && Float.round(y.(target) / 1, 1),
      ticks: ticks,
      log: log?,
      from: from,
      to: to
    }
  end

  # "0" for a count you want down to nothing, else "10 or higher" / "3 or lower".
  defp target_text(%{"target" => t, "direction" => "down"}) when t == 0, do: "0"
  defp target_text(%{"target" => t} = m), do: AgentLive.fmt_value(t) <> if(m["direction"] == "down", do: " or lower", else: " or higher")

  @doc false
  # How far from the start toward the target, as a share: nil without both.
  def progress(%{"start" => start, "target" => target}, current)
      when is_number(start) and is_number(target) and is_number(current) and start != target do
    (start - current) / (start - target)
  end

  def progress(_metric, _current), do: nil

  defp progress_text(metric, current) do
    case progress(metric, current) do
      nil -> ""
      share -> " · #{round(max(min(share, 1), 0) * 100)}% of the way"
    end
  end

  defp latest(times) do
    times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime)
  end

  attr :milestones, :list, required: true
  attr :run_link, :any, default: nil, doc: "fn run_id -> path, or nil for no links"
  attr :can_decide, :boolean, default: false, doc: "show approve / send back on milestones awaiting approval"

  def milestones(assigns) do
    assigns = assign(assigns, shown: Enum.reject(assigns.milestones, &(&1.status == "dropped")))

    ~H"""
    <ol id="goal-milestones" class="space-y-1">
      <%= for m <- @shown do %>
        <li id={"milestone-#{m.id}"} class="flex gap-3 bg-gray-50 dark:bg-gray-900 border border-gray-200 dark:border-gray-800 rounded px-3 py-2">
          <span class={["mt-0.5 w-4 h-4 shrink-0 rounded-full border flex items-center justify-center text-[10px]",
            case m.status do
              "done" -> "bg-green-500 border-green-500 text-white"
              "checking" -> "border-blue-500 border-dashed"
              "awaiting_approval" -> "border-yellow-500 bg-yellow-100 dark:bg-yellow-900/40"
              _ -> "border-gray-400 dark:border-gray-600"
            end]}>
            <%= if m.status == "done", do: "✓" %>
          </span>
          <div class="min-w-0 flex-1">
            <div class="flex flex-wrap items-baseline gap-x-3">
              <span class="text-sm text-gray-900 dark:text-white"><%= m.title %></span>
              <%= if m.status == "checking" do %><span class="text-xs text-blue-600 dark:text-blue-400">being checked</span><% end %>
              <%= if m.status == "awaiting_approval" do %><span class="text-xs text-yellow-700 dark:text-yellow-400">awaiting approval</span><% end %>
              <%= if m.needs_approval && m.status == "pending" do %><span class="text-xs text-gray-500">needs approval</span><% end %>
              <%= if m.due_at && m.status != "done" do %>
                <span class="text-xs text-gray-500">due <.local_time id={"milestone-#{m.id}-due"} at={m.due_at} format="date" /></span>
              <% end %>
              <%= if m.completed_at do %>
                <span class="text-xs text-gray-500">done <.local_time id={"milestone-#{m.id}-done"} at={m.completed_at} format="date" />
                  <%= if m.completed_by_run_id && @run_link do %>
                    · <.link navigate={@run_link.(m.completed_by_run_id)} class="hover:text-gray-700 dark:hover:text-gray-300">run #<%= m.completed_by_run_id %></.link>
                  <% end %>
                </span>
              <% end %>
            </div>
            <%= if m.check do %><p class="text-xs text-gray-500 mt-0.5">Check: <%= m.check %></p><% end %>
            <%= if m.evidence do %><p class="text-xs text-gray-700 dark:text-gray-300 mt-1 whitespace-pre-wrap break-words"><%= m.evidence %></p><% end %>
            <%= if m.check_result do %>
              <p class={["text-xs mt-1 whitespace-pre-wrap break-words", if(m.status == "pending", do: "text-red-700 dark:text-red-400", else: "text-gray-500")]}><%= if m.status == "pending", do: "Sent back: ", else: "Checker: " %><%= m.check_result %></p>
            <% end %>
            <%= if m.approved_by do %><p class="text-xs text-gray-500 mt-0.5">Approved by <%= m.approved_by %></p><% end %>
            <%= if @can_decide and m.status == "awaiting_approval" do %>
              <div class="flex gap-2 mt-2">
                <button id={"approve-#{m.id}"} phx-click="decide" phx-value-id={m.id} phx-value-approve="true" class="text-xs bg-gray-900 dark:bg-white text-white dark:text-gray-950 font-medium px-3 py-1 rounded">Approve</button>
                <button id={"send-back-#{m.id}"} phx-click="decide" phx-value-id={m.id} phx-value-approve="false" class="text-xs border border-gray-300 dark:border-gray-700 text-gray-700 dark:text-gray-300 hover:border-gray-500 px-3 py-1 rounded">Send back</button>
              </div>
            <% end %>
          </div>
        </li>
      <% end %>
    </ol>
    <%= if @shown == [] do %><p class="text-xs text-gray-500">No milestones yet.</p><% end %>
    """
  end

  attr :entries, :list, required: true
  attr :run_link, :any, default: nil

  # The goal's log, newest first: one line per change.
  def log(assigns) do
    ~H"""
    <ul id="goal-log" class="divide-y divide-gray-200 dark:divide-gray-800 border border-gray-200 dark:border-gray-800 rounded">
      <%= for e <- @entries do %>
        <li id={"entry-#{e.id}"} class="px-3 py-2 flex flex-col sm:flex-row gap-x-3 gap-y-0.5">
          <span class="text-xs text-gray-500 sm:w-40 shrink-0"><.local_time id={"entry-#{e.id}-at"} at={e.inserted_at} /></span>
          <span class="text-xs text-gray-500 sm:w-20 shrink-0"><%= e.kind %></span>
          <span class="text-xs text-gray-800 dark:text-gray-200 min-w-0 flex-1 whitespace-pre-wrap break-words"><%= entry_text(e) %></span>
          <span class="text-xs text-gray-500 shrink-0">
            <%= cond do %>
              <% e.run_id && @run_link -> %><.link navigate={@run_link.(e.run_id)} class="hover:text-gray-700 dark:hover:text-gray-300">run #<%= e.run_id %></.link>
              <% e.by -> %><%= e.by %>
              <% true -> %>
            <% end %>
          </span>
        </li>
      <% end %>
    </ul>
    <%= if @entries == [] do %><p class="text-xs text-gray-500">Nothing yet.</p><% end %>
    """
  end

  @doc "One log entry as a line of text."
  def entry_text(%{kind: "created", data: d}), do: "Goal set: #{d["title"]}"
  def entry_text(%{kind: "note", data: d}), do: d["text"] || ""
  def entry_text(%{kind: "metric", data: d}), do: "Reading: #{AgentLive.fmt_value(d["value"])}"
  def entry_text(%{kind: "status", data: d}), do: "#{d["from"]} → #{d["to"]}#{if d["reason"], do: " (#{d["reason"]})"}"
  def entry_text(%{kind: "edit", data: d}), do: "Changed #{Enum.join(d["fields"] || [], ", ")}"
  def entry_text(%{kind: "budget", data: d}), do: d["message"] || "Budget"

  def entry_text(%{kind: "review", data: d}), do: d["text"] || ""
  def entry_text(%{kind: "check", data: d}), do: "#{if d["pass"], do: "Passed", else: "Failed"}: #{d["title"]} — #{d["reason"]}"

  def entry_text(%{kind: "milestone", data: %{"action" => "submitted"} = d}),
    do: "Submitted: #{d["title"]}#{if d["evidence"], do: " — #{d["evidence"]}"}"

  def entry_text(%{kind: "milestone", data: %{"action" => "done"} = d}),
    do: "Done: #{d["title"]}#{if d["evidence"], do: " — #{d["evidence"]}"}"

  def entry_text(%{kind: "milestone", data: %{"action" => "plan"} = d}) do
    added = Enum.map(d["added"] || [], &"+ #{&1["title"]}")
    dropped = Enum.map(d["dropped"] || [], &"− #{&1["title"]}")
    Enum.join(added ++ dropped, "\n")
  end

  def entry_text(%{kind: "milestone", data: d}), do: "#{String.capitalize(d["action"] || "")}: #{d["title"]}"
  def entry_text(%{data: d}), do: inspect(d)
end
