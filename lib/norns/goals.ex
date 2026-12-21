defmodule Norns.Goals do
  @moduledoc """
  Goals: what a subagent works toward over days or weeks, across many runs.

  A goal holds the target, the checks that say it is done (`done_when`), an
  optional metric, a deadline, a budget, milestones, and a short status note
  the subagent keeps current. Every change is kept as a dated entry
  (`Norns.Goals.Entry`), so the goal has its own log beside the runs'.

  A subagent has at most one open (active or paused) goal. While it is
  active:

    * every run of the subagent carries the goal's id (`runs.goal_id`), so a
      goal's runs and spend are one query
    * each LLM task carries the goal (`envelope/1`), and the worker puts it in
      the prompt, the way it does the conversation summary: a run that starts
      with no history still knows what it is for and where things stand
    * the subagent is offered the goal built-ins: `goal_read`, `goal_update`
      and `milestone_complete`

  A subagent may write its note, record metric readings, add or drop pending
  milestones, complete a milestone (with evidence) and mark the goal done
  once no milestone is pending. It may not abandon its goal, move its
  deadline or raise its budget: people do that, through the API or the
  dashboard.
  """

  import Ecto.Query
  require Logger

  alias Ecto.Multi
  alias Norns.Repo
  alias Norns.Goals.{Entry, Goal, Milestone}
  alias Norns.Runs.{Cost, Run, RunEvent}
  alias Norns.Subagents.Subagent

  @builtins ~w(goal_read goal_update milestone_complete)
  @checker_builtins ~w(milestone_verdict)
  @llm_events ["llm_response", "context_compacted"]

  @open_milestone ~w(pending checking awaiting_approval)

  @max_note 4_000
  @max_evidence 4_000
  @max_milestones 50

  @doc "Names of the goal built-ins a goal's own subagent gets."
  def builtin_names, do: @builtins

  @doc "Names of the built-ins a goal's checker gets."
  def checker_builtin_names, do: @checker_builtins

  # -- reading -----------------------------------------------------------------

  @doc "A goal by id within the account, with its milestones, or nil."
  def get_goal(account_id, id) do
    Goal
    |> where([g], g.account_id == ^account_id and g.id == ^id)
    |> preload(:milestones)
    |> Repo.one()
  end

  @doc """
  Goals in the account, newest first. Options: `:agent_id`, `:subagent_id`,
  `:status` (one or a list), `:limit` (default 100).
  """
  def list_goals(account_id, opts \\ []) do
    Goal
    |> where([g], g.account_id == ^account_id)
    |> maybe_where(:agent_id, opts[:agent_id])
    |> maybe_where(:subagent_id, opts[:subagent_id])
    |> maybe_status(opts[:status])
    |> order_by([g], desc: g.id)
    |> limit(^Keyword.get(opts, :limit, 100))
    |> preload(:milestones)
    |> Repo.all()
  end

  defp maybe_where(q, _field, nil), do: q
  defp maybe_where(q, field, value), do: where(q, [g], field(g, ^field) == ^value)

  defp maybe_status(q, nil), do: q
  defp maybe_status(q, statuses) when is_list(statuses), do: where(q, [g], g.status in ^statuses)
  defp maybe_status(q, status), do: where(q, [g], g.status == ^status)

  @doc "The subagent's open (active or paused) goal, or nil."
  def open_goal(subagent_id) when is_integer(subagent_id) do
    Goal
    |> where([g], g.subagent_id == ^subagent_id and g.status in ^Goal.open_statuses())
    |> preload(:milestones)
    |> Repo.one()
  end

  def open_goal(_), do: nil

  @doc "The subagent's active goal, or nil."
  def active_goal(subagent_id) do
    case open_goal(subagent_id) do
      %Goal{status: "active"} = goal -> goal
      _ -> nil
    end
  end

  @doc "The id of the subagent's active goal, or nil: what a new run is stamped with."
  def active_goal_id(subagent_id) when is_integer(subagent_id) do
    Repo.one(from g in Goal, where: g.subagent_id == ^subagent_id and g.status == "active", select: g.id)
  end

  def active_goal_id(_), do: nil

  @doc """
  The goal's entries, newest first. Options: `:kind` (one or a list),
  `:limit` (default 100), `:before_id` for paging, `:after_id`.
  """
  def entries(%Goal{id: goal_id}, opts \\ []) do
    Entry
    |> where([e], e.goal_id == ^goal_id)
    |> then(fn q ->
      case opts[:kind] do
        nil -> q
        kinds when is_list(kinds) -> where(q, [e], e.kind in ^kinds)
        kind -> where(q, [e], e.kind == ^kind)
      end
    end)
    |> then(fn q ->
      case opts[:before_id] do
        nil -> q
        id -> where(q, [e], e.id < ^id)
      end
    end)
    |> then(fn q ->
      case opts[:after_id] do
        nil -> q
        id -> where(q, [e], e.id > ^id)
      end
    end)
    |> order_by([e], desc: e.id)
    |> limit(^Keyword.get(opts, :limit, 100))
    |> Repo.all()
  end

  @doc """
  Metric readings, oldest first: `[%{at: DateTime, value: float}]`. Only
  readings since the metric last changed what it measures (a new name, unit
  or direction): older ones measured something else.
  """
  def metric_series(%Goal{} = goal, limit \\ 500) do
    goal
    |> entries(kind: "metric", limit: limit, after_id: metric_reset_id(goal))
    |> Enum.reverse()
    |> Enum.map(&%{at: &1.inserted_at, value: &1.data["value"]})
  end

  @doc """
  The days the metric ended at its target: for each day, in the goal's
  `review_timezone` (UTC if none), whose last reading meets the target,
  `%{date: Date, from: DateTime, to: DateTime}` with the day's bounds in UTC.
  Oldest first; empty when the metric has no target.
  """
  def target_days(%Goal{metric: %{"target" => target} = metric} = goal) when is_number(target) do
    {days, _today} = daily_last(goal)

    for day <- days, at_target?(metric, day.value), do: Map.delete(day, :value)
  end

  def target_days(%Goal{}), do: []

  @doc """
  Where a goal that must hold its target for `metric.hold_days` days in a
  row stands, or nil when the metric has no `hold_days`:
  `%{hold_days:, days:, today:, best:}`. `days` is the run of finished days
  (in the review time zone) that ended at the target, up to yesterday;
  `today` is whether the latest reading is at the target; `best` is the
  longest such run so far. A day with no reading keeps the day before's.
  """
  def hold(%Goal{metric: %{"target" => target, "hold_days" => hold_days} = metric} = goal)
      when is_number(target) and is_integer(hold_days) do
    {days, today} = daily_last(goal)
    by_date = Map.new(days, &{&1.date, &1.value})

    {runs, value} =
      case days do
        [] ->
          {[], nil}

        [first | _] ->
          Enum.reduce(Date.range(first.date, Date.add(today, -1), 1), {[0], nil}, fn date, {[run | rest], prev} ->
            value = Map.get(by_date, date, prev)
            if at_target?(metric, value), do: {[run + 1 | rest], value}, else: {[0, run | rest], value}
          end)
      end

    value = Map.get(by_date, today, value)

    %{
      hold_days: hold_days,
      days: List.first(runs, 0),
      today: at_target?(metric, value),
      best: Enum.max([0 | runs])
    }
  end

  def hold(%Goal{}), do: nil

  @kinds ~w(reach reduce hold within rate)

  @doc """
  The shape of a goal's metric, which decides how it is shown: `reach` (get
  a number up to a target), `reduce` (bring a count down to one), `hold`
  (reach the target, then keep it `hold_days` days in a row), `within`
  (stay inside a limit day after day) or `rate` (a count per `period`, week
  or month). The metric's `kind` when it names one, else `hold` when it has
  `hold_days`, `reduce` when its direction is down, `reach` otherwise.
  """
  def metric_kind(%{"kind" => kind}) when kind in @kinds, do: kind
  def metric_kind(%{"hold_days" => days}) when is_integer(days), do: "hold"
  def metric_kind(%{"direction" => "down"}), do: "reduce"
  def metric_kind(%{}), do: "reach"
  def metric_kind(_), do: nil

  @doc false
  def metric_kinds, do: @kinds

  @doc """
  Where a goal's metric stands, for the dashboard: `%{kind:, first:, pace:,
  hold:, within:, periods:}`, nil without a metric. `first` is the metric's
  `start`, else its first reading. `pace` (reach, reduce and hold goals with
  a target and a deadline) compares the latest reading with a straight line
  from `first` at the goal's start to the target at the deadline (for a hold
  goal, at the last day a full run can start): `%{state: :ahead | :on |
  :behind, days:, line: [{at, value}]}`, `days` being how far ahead or
  behind the line the latest reading is, in days. A falling metric that
  spans ten times or more (1,922 down to 0) is paced on a log scale, the
  way it is charted. `hold`, `within` and
  `periods` are filled for their kinds (`hold/1`, `within/1`, `periods/1`).
  """
  def metric_status(goal, now \\ DateTime.utc_now())

  def metric_status(%Goal{metric: metric} = goal, now) when is_map(metric) do
    kind = metric_kind(metric)
    first = if is_number(metric["start"]), do: metric["start"], else: first_reading(goal)

    %{
      kind: kind,
      first: first,
      pace: pace(goal, kind, first, now),
      hold: if(kind == "hold", do: hold(goal)),
      within: if(kind == "within", do: within(goal)),
      periods: if(kind == "rate", do: periods(goal))
    }
  end

  def metric_status(%Goal{}, _now), do: nil

  defp first_reading(%Goal{id: goal_id} = goal) do
    reset = metric_reset_id(goal) || 0

    Repo.one(
      from e in Entry,
        where: e.goal_id == ^goal_id and e.kind == "metric" and e.id > ^reset,
        order_by: [asc: e.id],
        limit: 1,
        select: e.data
    )
    |> then(&(&1 && &1["value"]))
  end

  defp pace(%Goal{deadline: deadline, started_at: started_at, metric: metric, metric_value: current}, kind, first, now)
       when kind in ~w(reach reduce hold) and not is_nil(deadline) and not is_nil(started_at) and is_number(first) and is_number(current) do
    target = metric["target"]
    hold_days = metric["hold_days"]

    finish =
      if kind == "hold" and is_integer(hold_days), do: DateTime.add(deadline, -hold_days * 86_400), else: deadline

    if is_number(target) and target != first and DateTime.compare(finish, started_at) == :gt do
      total = DateTime.diff(finish, started_at)
      log? = target < first and target >= 0 and first >= 10 * max(target, 1)
      scale = if log?, do: &:math.log10(&1 + 1), else: & &1
      unscale = if log?, do: &(:math.pow(10, &1) - 1), else: & &1
      {a, b} = {scale.(first), scale.(target)}

      # How far along the line the latest reading is, so when the line is
      # due there; the reading is that many days ahead of (or behind) it.
      reached = min(max((scale.(max(current, 0)) - a) / (b - a), 0), 1)
      due = DateTime.add(started_at, round(total * reached))
      days = DateTime.diff(due, now) / 86_400

      %{
        state: pace_state(days),
        days: abs(days),
        line: for(i <- 0..24, do: {DateTime.add(started_at, round(total * i / 24)), unscale.(a + (b - a) * i / 24)})
      }
    end
  end

  defp pace(_goal, _kind, _first, _now), do: nil

  defp pace_state(days) when days > 1, do: :ahead
  defp pace_state(days) when days < -1, do: :behind
  defp pace_state(_days), do: :on

  @doc """
  For a `within` metric, how its days have gone: `%{days:, ok:, today:,
  recent:}`. `days` counts the finished days since the first reading (in the
  review time zone, a day with no reading keeping the day before's), `ok`
  those that ended inside the limit, `today` whether the latest reading is
  inside it, `recent` the last 30 finished days oldest first (true = inside).
  """
  def within(%Goal{metric: %{"target" => target} = metric} = goal) when is_number(target) do
    {days, today} = daily_last(goal)
    by_date = Map.new(days, &{&1.date, &1.value})

    {results, value} =
      case days do
        [] ->
          {[], nil}

        [first | _] ->
          Date.range(first.date, Date.add(today, -1), 1)
          |> Enum.map_reduce(nil, fn date, prev ->
            value = Map.get(by_date, date, prev)
            {at_target?(metric, value), value}
          end)
      end

    %{
      days: length(results),
      ok: Enum.count(results, & &1),
      today: at_target?(metric, Map.get(by_date, today, value)),
      recent: Enum.take(results, -30)
    }
  end

  def within(%Goal{}), do: nil

  @doc """
  For a `rate` metric, the last reading of each `period` (week from Monday,
  or month, in the review time zone): `[%{from:, to:, value:, met:}]`,
  oldest first, the current period last. Each reading is the count for its
  period so far.
  """
  def periods(%Goal{metric: %{"target" => target} = metric} = goal) when is_number(target) do
    unit = if metric["period"] == "month", do: "month", else: "week"
    step = if unit == "month", do: "1 month", else: "7 days"
    tz = goal.review_timezone || "Etc/UTC"

    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT timezone($2, p), timezone($2, p + ($5::text)::interval), v
        FROM (
          SELECT DISTINCT ON (p) p, v FROM (
            SELECT e.id, (e.data->>'value')::float AS v,
                   date_trunc($4, timezone($2, e.inserted_at AT TIME ZONE 'UTC')) AS p
            FROM goal_entries e
            WHERE e.goal_id = $1 AND e.kind = 'metric' AND e.id > $3
          ) r
          ORDER BY p, id DESC
        ) last
        ORDER BY p
        """,
        [goal.id, tz, metric_reset_id(goal) || 0, unit, step]
      )

    Enum.map(rows, fn [from, to, value] -> %{from: from, to: to, value: value, met: at_target?(metric, value)} end)
  end

  def periods(%Goal{}), do: []

  defp at_target?(_metric, nil), do: false
  defp at_target?(%{"direction" => "down", "target" => target}, value), do: value <= target
  defp at_target?(%{"target" => target}, value), do: value >= target

  # The last reading of each day in the goal's review time zone, oldest
  # first, and today's date there.
  defp daily_last(%Goal{} = goal) do
    tz = goal.review_timezone || "Etc/UTC"

    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT d, timezone($2, d::timestamp), timezone($2, (d + 1)::timestamp), v, timezone($2, now())::date
        FROM (
          SELECT DISTINCT ON (d) d, v FROM (
            SELECT e.id, (e.data->>'value')::float AS v, timezone($2, e.inserted_at AT TIME ZONE 'UTC')::date AS d
            FROM goal_entries e
            WHERE e.goal_id = $1 AND e.kind = 'metric' AND e.id > $3
          ) r
          ORDER BY d, id DESC
        ) last
        ORDER BY d
        """,
        [goal.id, tz, metric_reset_id(goal) || 0]
      )

    today =
      case rows do
        [[_, _, _, _, today] | _] -> today
        [] -> Repo.query!("SELECT timezone($1, now())::date", [tz]).rows |> hd() |> hd()
      end

    {Enum.map(rows, fn [date, from, to, value, _] -> %{date: date, from: from, to: to, value: value} end), today}
  end

  # The last person edit that changed what the metric measures; readings
  # before it don't count.
  defp metric_reset_id(%Goal{id: goal_id}) do
    Repo.one(
      from e in Entry,
        where: e.goal_id == ^goal_id and e.kind == "edit" and fragment("(?->>'metric_reset')::boolean", e.data),
        select: max(e.id)
    )
  end

  @doc "The goal's runs, newest first."
  def runs(%Goal{id: goal_id, account_id: account_id}, opts \\ []) do
    Run
    |> where([r], r.account_id == ^account_id and r.goal_id == ^goal_id)
    |> order_by([r], desc: r.id)
    |> limit(^Keyword.get(opts, :limit, 50))
    |> Repo.all()
  end

  @doc "How many runs the goal has had."
  def run_count(%Goal{id: goal_id, account_id: account_id}) do
    Repo.one(from r in Run, where: r.account_id == ^account_id and r.goal_id == ^goal_id, select: count(r.id))
  end

  @doc """
  What the goal's runs have spent so far: `%{usd: Decimal, unpriced: [...]}`
  as `Norns.Runs.Cost.of_usages/1` returns it.
  """
  def spend(%Goal{id: goal_id, account_id: account_id}) do
    RunEvent
    |> join(:inner, [e], r in Run, on: r.id == e.run_id)
    |> where([e, r], e.account_id == ^account_id and r.account_id == ^account_id and r.goal_id == ^goal_id)
    |> where([e], e.event_type in @llm_events)
    |> group_by([e], fragment("?->>'model'", e.payload))
    |> select([e], {
      fragment("?->>'model'", e.payload),
      %{
        "input_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'input_tokens')::bigint, 0)", e.payload)), :integer),
        "output_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'output_tokens')::bigint, 0)", e.payload)), :integer),
        "cache_read_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'cache_read_tokens')::bigint, 0)", e.payload)), :integer),
        "cache_write_tokens" => type(sum(fragment("COALESCE((?->'usage'->>'cache_write_tokens')::bigint, 0)", e.payload)), :integer)
      }
    })
    |> Repo.all()
    |> Cost.of_usages()
  end

  # -- people's writes (API, dashboard, MCP) -----------------------------------

  @doc """
  Set a goal for `subagent`. `attrs` (string keys): `title`, `target`,
  `done_when` (list), `metric`, `deadline`, `budget_usd`, `status_note`,
  and `milestones` (a list of `%{"title", "check"?, "due_at"?}`). `by` names
  who set it.
  """
  def create_goal(account_id, %Subagent{} = subagent, attrs, by \\ nil) when is_map(attrs) do
    attrs = stringify(attrs)

    with {:ok, milestones} <- parse_milestones(Map.get(attrs, "milestones", [])),
         {:ok, checker} <- resolve_checker(account_id, subagent, attrs) do
      goal_attrs =
        attrs
        |> Map.take(~w(title target done_when metric deadline budget_usd fresh_runs rollover_at status_note review_cron review_timezone public_tools))
        |> Map.merge(%{
          "account_id" => account_id,
          "agent_id" => subagent.agent_id,
          "subagent_id" => subagent.id,
          "created_by" => by,
          "status" => "active"
        })
        |> put_checker(checker)

      Multi.new()
      |> Multi.insert(:goal, %Goal{} |> Goal.create_changeset(goal_attrs) |> put_public(attrs, %Goal{}))
      |> Multi.run(:milestones, fn repo, %{goal: goal} -> insert_milestones(repo, goal, milestones, 0) end)
      |> Multi.run(:note, fn repo, %{goal: goal} ->
        if is_binary(goal.status_note) and goal.status_note != "" do
          goal |> Ecto.Changeset.change(note_version: 1) |> repo.update()
        else
          {:ok, goal}
        end
      end)
      |> Multi.run(:entry, fn repo, %{goal: goal} ->
        insert_entry(repo, goal, "created", %{"title" => goal.title, "target" => goal.target}, by: by)
      end)
      |> Multi.run(:review, fn _repo, %{goal: goal} -> sync_review_trigger(goal) end)
      |> Repo.transaction()
      |> case do
        {:ok, %{review: goal}} -> {:ok, broadcast(reload(goal))}
        {:error, _step, reason, _} -> {:error, reason}
      end
    end
  end

  @doc """
  A person changes a goal: any of `title`, `target`, `done_when`, `metric`,
  `deadline`, `budget_usd`, `status` (including `abandoned`, or `active` to
  reopen), `status_note`, plus `add_milestones` and `drop_milestones` (ids).
  """
  def update_goal(%Goal{} = goal, attrs, by \\ nil) when is_map(attrs) do
    attrs = stringify(attrs)
    fields = Map.take(attrs, ~w(title target done_when metric deadline budget_usd fresh_runs rollover_at status status_note review_cron review_timezone public_tools))

    with {:ok, added} <- parse_milestones(Map.get(attrs, "add_milestones", [])),
         {:ok, dropped} <- parse_ids(Map.get(attrs, "drop_milestones", [])),
         {:ok, checker} <- resolve_checker(goal.account_id, %{agent_id: goal.agent_id}, attrs) do
      fields = if Map.has_key?(attrs, "checker"), do: put_checker(fields, checker), else: fields
      changeset = goal |> Goal.update_changeset(fields) |> put_public(attrs, goal)

      changeset =
        if Map.has_key?(changeset.changes, :status_note),
          do: Ecto.Changeset.put_change(changeset, :note_version, goal.note_version + 1),
          else: changeset

      changeset =
        if metric_reset?(goal.metric, Ecto.Changeset.get_change(changeset, :metric)),
          do: Ecto.Changeset.put_change(changeset, :metric_value, nil),
          else: changeset

      Multi.new()
      |> Multi.update(:goal, changeset)
      |> Multi.run(:added, fn repo, %{goal: updated} -> insert_milestones(repo, updated, added, next_position(goal)) end)
      |> Multi.run(:dropped, fn repo, _ -> drop_milestones(repo, goal, dropped) end)
      |> Multi.run(:entries, fn repo, %{goal: updated, added: added, dropped: dropped} ->
        record_person_entries(repo, goal, updated, changeset, added, dropped, by)
      end)
      |> Multi.run(:review, fn _repo, %{goal: updated} -> sync_review_trigger(updated) end)
      |> Repo.transaction()
      |> case do
        {:ok, %{review: updated}} -> {:ok, broadcast(reload(updated))}
        {:error, _step, reason, _} -> {:error, reason}
      end
    end
  end

  defp record_person_entries(repo, before, updated, changeset, added, dropped, by) do
    changed = changeset.changes |> Map.drop([:note_version, :finished_at, :public_token]) |> Map.keys()
    changed = if Map.has_key?(changeset.changes, :public_token), do: changed ++ [:public], else: changed

    entries =
      [
        {Enum.any?(changed, &(&1 not in [:status, :status_note, :metric_value])), "edit",
         edit_data(changed, before.metric, Ecto.Changeset.get_change(changeset, :metric))},
        {:status in changed, "status", %{"from" => before.status, "to" => updated.status}},
        {:status_note in changed, "note", %{"text" => updated.status_note, "version" => updated.note_version}}
      ] ++
        Enum.map(added, &{true, "milestone", %{"milestone_id" => &1.id, "title" => &1.title, "action" => "added"}}) ++
        Enum.map(dropped, &{true, "milestone", %{"milestone_id" => &1.id, "title" => &1.title, "action" => "dropped"}})

    entries
    |> Enum.filter(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {_, kind, data}, {:ok, acc} ->
      case insert_entry(repo, updated, kind, data, by: by) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp edit_data(changed, old_metric, new_metric) do
    fields = changed |> Enum.reject(&(&1 in [:status, :status_note, :metric_value])) |> Enum.map(&to_string/1)
    data = %{"fields" => fields}
    if metric_reset?(old_metric, new_metric), do: Map.put(data, "metric_reset", true), else: data
  end

  # A metric that now measures something else: a new name, unit or direction.
  # Its old readings stop counting.
  defp metric_reset?(%{} = old, %{} = new) do
    Enum.any?(~w(name unit direction), fn k ->
      Map.get(stringify(old), k, default_metric(k)) != Map.get(stringify(new), k, default_metric(k))
    end)
  end

  defp metric_reset?(_old, _new), do: false

  defp default_metric("direction"), do: "up"
  defp default_metric(_), do: nil

  # -- the subagent's writes (built-ins) ---------------------------------------

  @doc """
  The `goal_read` built-in: the goal in full, with recent notes, metric
  readings and spend.
  """
  def tool_read(%Goal{} = goal) do
    goal = reload(goal)

    recent =
      goal
      |> entries(limit: 20)
      |> Enum.map(&describe_entry/1)

    report = goal |> entries(kind: "report", limit: 1) |> List.first()

    {:ok,
     describe(goal)
     |> Map.merge(%{"recent_changes" => recent, "runs" => run_count(goal)})
     |> put_some("report", report && report.data["text"])}
  end

  @doc """
  The `goal_update` built-in. `ctx` carries `:run` and `:tool_call_id`.
  `args`: `note`, `metric_value`, `add_milestones`, `drop_milestones`,
  `report` (a progress report for people), `status` (`"done"` only, and
  only with no milestone pending).

  A call replayed after a crash finds the entries it wrote and changes
  nothing.
  """
  def tool_update(ctx, %Goal{} = goal, args) when is_map(args) do
    goal = reload(goal)

    if applied?(ctx) do
      {:ok, Map.put(describe(goal), "already_applied", true)}
    else
      with :ok <- writable(goal),
           {:ok, note} <- optional_text(args, "note", @max_note),
           {:ok, review} <- optional_text(args, "review", @max_note),
           {:ok, report} <- optional_text(args, "report", @max_note),
           {:ok, value} <- metric_value(goal, args),
           {:ok, added} <- parse_milestones(Map.get(args, "add_milestones") || []),
           {:ok, dropped} <- parse_ids(Map.get(args, "drop_milestones") || []),
           {:ok, status} <- agent_status(goal, args, dropped),
           :ok <- something_to_do([note, review, report, value, status], added, dropped) do
        run_id = ctx.run && ctx.run.id
        opts = [run_id: run_id, tool_call_id: ctx.tool_call_id]

        changes =
          %{}
          |> then(&if note, do: Map.merge(&1, %{status_note: note, note_version: goal.note_version + 1}), else: &1)
          |> then(&if value, do: Map.put(&1, :metric_value, value), else: &1)

        Multi.new()
        |> Multi.update(:goal, Ecto.Changeset.change(goal, changes))
        |> Multi.run(:added, fn repo, _ -> insert_milestones(repo, goal, added, next_position(goal)) end)
        |> Multi.run(:dropped, fn repo, _ -> drop_milestones(repo, goal, dropped, pending_only: true) end)
        |> Multi.run(:note, fn repo, %{goal: g} ->
          if note, do: insert_entry(repo, g, "note", %{"text" => note, "version" => g.note_version}, opts), else: {:ok, nil}
        end)
        |> Multi.run(:review, fn repo, %{goal: g} ->
          if review, do: insert_entry(repo, g, "review", %{"text" => review}, opts), else: {:ok, nil}
        end)
        |> Multi.run(:report, fn repo, %{goal: g} ->
          if report, do: insert_entry(repo, g, "report", %{"text" => report}, opts), else: {:ok, nil}
        end)
        |> Multi.run(:metric, fn repo, %{goal: g} ->
          if value, do: insert_entry(repo, g, "metric", %{"value" => value}, opts), else: {:ok, nil}
        end)
        |> Multi.run(:milestones, fn repo, %{goal: g, added: added, dropped: dropped} ->
          data = %{
            "action" => "plan",
            "added" => Enum.map(added, &%{"milestone_id" => &1.id, "title" => &1.title}),
            "dropped" => Enum.map(dropped, &%{"milestone_id" => &1.id, "title" => &1.title})
          }

          if added != [] or dropped != [], do: insert_entry(repo, g, "milestone", data, opts), else: {:ok, nil}
        end)
        |> Multi.run(:status, fn repo, %{goal: g} ->
          if status, do: set_status(repo, g, status, "marked done by the subagent", opts), else: {:ok, g}
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{status: g}} ->
            g = broadcast(reload(g))
            if report, do: announce_report(g, report, run_id)
            {:ok, describe(g)}

          {:error, _step, %Ecto.Changeset{} = cs, _} -> already_or_error(goal, cs)
          {:error, _step, reason, _} when is_binary(reason) -> {:error, reason}
          {:error, _step, reason, _} -> {:error, inspect(reason)}
        end
      end
    end
  end

  @doc """
  Publishes the `goal.report` event (`Norns.Events`, from core) for a new
  progress report, so another Agent in the account (a personal assistant
  that talks to the owner) can pass it on. Its payload: `goal_id`, `title`,
  `agent` (slug), `agent_name`, `report`, `metric` (name, value, target,
  unit, when the goal has one), `url` (the goal's dashboard page) and
  `run_id`. An event trigger can narrow by `agent` with `event_filter`.
  """
  def announce_report(%Goal{} = goal, text, run_id \\ nil) do
    agent = Norns.Agents.get_agent(goal.account_id, goal.agent_id)
    slug = agent && agent.slug

    payload =
      %{
        "goal_id" => goal.id,
        "title" => goal.title,
        "agent" => slug,
        "agent_name" => agent && agent.name,
        "report" => text,
        "url" => slug && "#{Norns.OAuth.base_url()}/agents/#{slug}/goals/#{goal.id}",
        "run_id" => run_id
      }
      |> put_some("metric", report_metric(goal))

    Norns.Events.publish(goal.account_id, "goal.report", payload, source: "core")
  rescue
    e ->
      require Logger
      Logger.warning("goal.report event for goal #{goal.id} failed: #{Exception.message(e)}")
      :error
  end

  defp report_metric(%Goal{metric: %{} = m} = goal),
    do: %{"name" => m["name"], "unit" => m["unit"], "target" => m["target"], "value" => goal.metric_value}

  defp report_metric(_), do: nil

  @doc """
  The `milestone_complete` built-in: mark a pending milestone done, with the
  evidence that its check passed. `args`: `milestone_id`, `evidence`.
  """
  def tool_complete_milestone(ctx, %Goal{} = goal, args) when is_map(args) do
    goal = reload(goal)

    if applied?(ctx) do
      {:ok, Map.put(describe(goal), "already_applied", true)}
    else
      with :ok <- writable(goal),
           {:ok, milestone} <- pending_milestone(goal, args["milestone_id"]),
           {:ok, evidence} <- required_text(args, "evidence", @max_evidence) do
        run_id = ctx.run && ctx.run.id
        now = DateTime.utc_now()

        # With a checker the milestone waits for its verdict; with approval
        # needed, for a person; otherwise it is done now.
        {status, action, next} =
          cond do
            goal.checker_subagent_id -> {"checking", "submitted", "the goal's checker will judge the evidence; you'll see the verdict on the goal"}
            milestone.needs_approval -> {"awaiting_approval", "submitted", "a person must approve it before it counts"}
            true -> {"done", "done", nil}
          end

        changes =
          %{status: status, evidence: evidence, completed_by_run_id: run_id}
          |> then(&if status == "done", do: Map.put(&1, :completed_at, now), else: &1)

        Multi.new()
        |> Multi.update(:milestone, Milestone.changeset(milestone, changes))
        |> Multi.run(:entry, fn repo, _ ->
          insert_entry(
            repo,
            goal,
            "milestone",
            %{"milestone_id" => milestone.id, "title" => milestone.title, "action" => action, "evidence" => evidence},
            run_id: run_id,
            tool_call_id: ctx.tool_call_id
          )
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{milestone: updated}} ->
            if status == "checking", do: start_check(goal, updated, run_id)
            goal = broadcast(reload(goal))
            pending = Enum.count(goal.milestones, &(&1.status == "pending"))

            {:ok,
             %{
               "milestone" => describe_milestone(Enum.find(goal.milestones, &(&1.id == milestone.id))),
               "pending_milestones" => pending,
               "goal" => describe(goal)
             }
             |> put_some("next", next)}

          {:error, _step, %Ecto.Changeset{} = cs, _} ->
            already_or_error(goal, cs)

          {:error, _step, reason, _} when is_binary(reason) ->
            {:error, reason}

          {:error, _step, reason, _} ->
            {:error, inspect(reason)}
        end
      end
    end
  end

  # -- checks and approvals ----------------------------------------------------

  @doc "Active goals whose checker is `subagent_id`."
  def checker_goals(subagent_id) when is_integer(subagent_id) do
    Goal
    |> where([g], g.checker_subagent_id == ^subagent_id and g.status == "active")
    |> preload(:milestones)
    |> Repo.all()
  end

  def checker_goals(_), do: []

  @doc "Whether `subagent_id` checks any active goal (it is offered `milestone_verdict`)."
  def checker?(subagent_id) when is_integer(subagent_id) do
    Repo.exists?(from g in Goal, where: g.checker_subagent_id == ^subagent_id and g.status == "active")
  end

  def checker?(_), do: false

  # The checker judges in a run of its own, started like an event: it reads
  # the evidence, verifies what it can with its tools and calls
  # milestone_verdict. Started after the milestone is committed, so the
  # verdict always finds it in `checking`.
  defp start_check(goal, milestone, run_id) do
    message =
      Enum.join(
        [
          "Check milestone ##{milestone.id} of goal ##{goal.id} (#{goal.title}).",
          "Goal target: #{goal.target}",
          "Milestone: #{milestone.title}",
          "Check: #{milestone.check || "(none given: judge against the goal's target)"}",
          "Evidence given: #{milestone.evidence}",
          "Verify what you can with your tools. Then call milestone_verdict with milestone_id #{milestone.id}, pass true or false, and the reason."
        ],
        "\n"
      )

    opts = [
      trigger_type: "event",
      conversation_key: "goal-#{goal.id}-check-#{milestone.id}-#{System.unique_integer([:positive])}",
      origin: %{"kind" => "goal_check", "goal_id" => goal.id, "milestone_id" => milestone.id, "run_id" => run_id}
    ]

    checker_id = goal.checker_subagent_id
    account_id = goal.account_id

    Task.start(fn ->
      case Norns.Subagents.Registry.send_message(account_id, checker_id, message, opts) do
        {:ok, _run_id} -> :ok
        {:error, reason} -> Logger.warning("Goal #{goal.id}: checker run for milestone #{milestone.id} did not start: #{inspect(reason)}")
      end
    end)
  end

  @doc """
  The `milestone_verdict` built-in, for a goal's checker: `milestone_id`,
  `pass` (boolean), `reason`. A pass marks the milestone done (or awaiting a
  person's approval when it needs one); a fail sends it back to pending with
  the reason, which the working subagent sees on its goal.
  """
  def tool_verdict(ctx, checker_subagent_id, args) when is_map(args) do
    with {:ok, [id]} <- parse_ids([args["milestone_id"]]),
         {:ok, reason} <- required_text(args, "reason", @max_evidence),
         {:ok, pass} <- parse_pass(args["pass"]),
         {:ok, goal, milestone} <- checking_milestone(checker_subagent_id, id) do
      if applied?(ctx) do
        {:ok, %{"milestone" => describe_milestone(Repo.reload(milestone)), "already_applied" => true}}
      else
        run_id = ctx.run && ctx.run.id
        now = DateTime.utc_now()

        status =
          cond do
            not pass -> "pending"
            milestone.needs_approval -> "awaiting_approval"
            true -> "done"
          end

        changes =
          %{status: status, check_result: reason, checked_at: now}
          |> then(&if status == "done", do: Map.put(&1, :completed_at, now), else: &1)

        Multi.new()
        |> Multi.update(:milestone, Milestone.changeset(milestone, changes))
        |> Multi.run(:entry, fn repo, _ ->
          insert_entry(
            repo,
            goal,
            "check",
            %{"milestone_id" => milestone.id, "title" => milestone.title, "pass" => pass, "reason" => reason},
            run_id: run_id,
            tool_call_id: ctx.tool_call_id
          )
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{milestone: m}} ->
            broadcast(goal)
            {:ok, %{"milestone" => describe_milestone(m), "recorded" => if(pass, do: "pass", else: "fail")}}

          {:error, _step, %Ecto.Changeset{} = cs, _} ->
            already_or_error(goal, cs)

          {:error, _step, reason, _} ->
            {:error, inspect(reason)}
        end
      end
    end
  end

  defp parse_pass(pass) when is_boolean(pass), do: {:ok, pass}
  defp parse_pass("true"), do: {:ok, true}
  defp parse_pass("false"), do: {:ok, false}
  defp parse_pass(_), do: {:error, "pass must be true or false"}

  defp checking_milestone(checker_subagent_id, id) do
    query =
      from m in Milestone,
        join: g in Goal,
        on: g.id == m.goal_id,
        where: m.id == ^id and g.checker_subagent_id == ^checker_subagent_id and g.status == "active",
        select: {g, m}

    case Repo.one(query) do
      {goal, %Milestone{status: "checking"} = m} -> {:ok, goal, m}
      {_goal, %Milestone{status: status}} -> {:error, "milestone #{id} is #{status}, not waiting for a check"}
      nil -> {:error, "no milestone #{id} on a goal you check"}
    end
  end

  @doc """
  A person approves (`approve: true`) or sends back a milestone awaiting
  approval, with an optional note. Sent back, it is pending again and the
  note is its `check_result`.
  """
  def decide_milestone(%Goal{} = goal, milestone_id, approve?, by, note \\ nil) do
    with {:ok, [id]} <- parse_ids([milestone_id]),
         %Milestone{status: "awaiting_approval"} = m <- Enum.find(reload(goal).milestones, &(&1.id == id)) || {:error, "no milestone #{milestone_id} on this goal"} do
      now = DateTime.utc_now()

      changes =
        if approve?,
          do: %{status: "done", completed_at: now, approved_by: by},
          else: %{status: "pending", check_result: note || "sent back by #{by}", checked_at: now}

      Multi.new()
      |> Multi.update(:milestone, Milestone.changeset(m, changes))
      |> Multi.run(:entry, fn repo, _ ->
        action = if approve?, do: "approved", else: "sent back"
        insert_entry(repo, goal, "milestone", %{"milestone_id" => m.id, "title" => m.title, "action" => action, "note" => note}, by: by)
      end)
      |> Repo.transaction()
      |> case do
        {:ok, _} -> {:ok, broadcast(reload(goal))}
        {:error, _step, reason, _} -> {:error, reason}
      end
    else
      %Milestone{status: status} -> {:error, "milestone is #{status}, not awaiting approval"}
      {:error, _} = error -> error
    end
  end

  @doc "Milestones awaiting a person's approval, across the Agent's goals."
  def awaiting_approval(%Goal{} = goal), do: Enum.filter(goal.milestones, &(&1.status == "awaiting_approval"))

  defp resolve_checker(account_id, %{agent_id: agent_id}, attrs) do
    case Map.get(attrs, "checker") do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, :none}

      ref ->
        found =
          case Integer.parse(to_string(ref)) do
            {n, ""} -> Repo.get_by(Subagent, id: n, account_id: account_id, agent_id: agent_id)
            _ -> Repo.get_by(Subagent, name: to_string(ref), account_id: account_id, agent_id: agent_id)
          end

        case found do
          %Subagent{archived_at: nil} = s -> {:ok, s}
          _ -> {:error, "checker #{inspect(ref)} is not a subagent of this agent"}
        end
    end
  end

  defp put_checker(attrs, nil), do: attrs
  defp put_checker(attrs, :none), do: Map.put(attrs, "checker_subagent_id", nil)
  defp put_checker(attrs, %Subagent{id: id}), do: Map.put(attrs, "checker_subagent_id", id)

  # The review schedule is an ordinary trigger on the goal's subagent, kept
  # in step with review_cron: made, changed, or removed with it, and
  # disabled while the goal is not active.
  defp sync_review_trigger(%Goal{} = goal) do
    existing = goal.review_trigger_id && Repo.get(Norns.Triggers.Trigger, goal.review_trigger_id)

    cond do
      is_nil(goal.review_cron) and existing ->
        Norns.Triggers.delete_trigger(existing)
        goal |> Ecto.Changeset.change(review_trigger_id: nil) |> Repo.update()

      is_nil(goal.review_cron) ->
        {:ok, goal}

      true ->
        attrs = %{
          account_id: goal.account_id,
          subagent_id: goal.subagent_id,
          kind: "schedule",
          name: "Goal review: #{String.slice(goal.title, 0, 80)}",
          cron: goal.review_cron,
          timezone: goal.review_timezone || "Etc/UTC",
          enabled: goal.status == "active",
          message:
            "Review your goal ##{goal.id}. Read it with goal_read, look at what the recent runs did and how the metric moved, " <>
              "then call goal_update with a review (what worked, what didn't, what you will change) and an updated note and plan."
        }

        result =
          if existing,
            do: Norns.Triggers.update_trigger(existing, attrs),
            else: Norns.Triggers.create_trigger(attrs)

        case result do
          {:ok, trigger} -> goal |> Ecto.Changeset.change(review_trigger_id: trigger.id) |> Repo.update()
          {:error, cs} -> {:error, changeset_message(cs)}
        end
    end
  end

  defp applied?(%{run: %{id: run_id}, tool_call_id: call_id}) when is_binary(call_id) do
    Repo.exists?(from e in Entry, where: e.run_id == ^run_id and e.tool_call_id == ^call_id)
  end

  defp applied?(_ctx), do: false

  defp already_or_error(goal, %Ecto.Changeset{errors: errors} = cs) do
    if Keyword.has_key?(errors, :run_id),
      do: {:ok, Map.put(describe(reload(goal)), "already_applied", true)},
      else: {:error, changeset_message(cs)}
  end

  defp writable(%Goal{status: "active"}), do: :ok
  defp writable(%Goal{status: status}), do: {:error, "the goal is #{status}; only an active goal can change"}

  defp agent_status(_goal, %{"status" => nil}, _dropped), do: {:ok, nil}
  defp agent_status(_goal, args, _dropped) when not is_map_key(args, "status"), do: {:ok, nil}

  defp agent_status(goal, %{"status" => "done"}, dropped) do
    dropped_ids = MapSet.new(dropped)

    open =
      Enum.filter(goal.milestones, &(&1.status in @open_milestone and not MapSet.member?(dropped_ids, &1.id)))

    if open == [],
      do: {:ok, "done"},
      else: {:error, "#{length(open)} milestone(s) still pending, being checked or awaiting approval: finish or drop them before marking the goal done"}
  end

  defp agent_status(_goal, %{"status" => other}, _dropped),
    do: {:error, "status can only be set to \"done\" (got #{inspect(other)}); ask a person to pause or abandon the goal"}

  defp something_to_do(values, added, dropped) do
    if Enum.all?(values, &is_nil/1) and added == [] and dropped == [],
      do: {:error, "nothing to update: give note, review, metric_value, add_milestones, drop_milestones or status"},
      else: :ok
  end

  defp metric_value(_goal, args) when not is_map_key(args, "metric_value"), do: {:ok, nil}
  defp metric_value(_goal, %{"metric_value" => nil}), do: {:ok, nil}
  defp metric_value(%Goal{metric: nil}, _args), do: {:error, "this goal has no metric to record"}
  defp metric_value(_goal, %{"metric_value" => v}) when is_number(v), do: {:ok, v / 1}

  defp metric_value(_goal, %{"metric_value" => v}) when is_binary(v) do
    case Float.parse(v) do
      {f, ""} -> {:ok, f}
      _ -> {:error, "metric_value must be a number"}
    end
  end

  defp metric_value(_goal, _), do: {:error, "metric_value must be a number"}

  defp pending_milestone(goal, id) do
    with {:ok, [id]} <- parse_ids([id]) do
      case Enum.find(goal.milestones, &(&1.id == id)) do
        %Milestone{status: "pending"} = m -> {:ok, m}
        %Milestone{status: status} -> {:error, "milestone #{id} is already #{status}"}
        nil -> {:error, "no milestone #{id} on this goal"}
      end
    end
  end

  # -- status changes from the runtime -----------------------------------------

  @doc """
  Close or reopen a goal outside a person's edit: `"missed"` at its
  deadline, `"paused"` over its budget. `reason` goes in the entry.
  """
  def set_status(%Goal{} = goal, status, reason) do
    case Repo.transaction(fn -> set_status(Repo, goal, status, reason, []) end) do
      {:ok, {:ok, g}} -> {:ok, broadcast(reload(g))}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp set_status(repo, goal, status, reason, opts) do
    with {:ok, updated} <- goal |> Goal.update_changeset(%{status: status}) |> repo.update(),
         {:ok, _} <-
           insert_entry(repo, updated, "status", %{"from" => goal.status, "to" => status, "reason" => reason}, opts) do
      sync_review_trigger(updated)
    end
  end

  # -- public page -------------------------------------------------------------

  @doc "An open-to-anyone goal by its public page token, or nil."
  def get_public_goal(token) when is_binary(token) and byte_size(token) >= 16 do
    Goal
    |> where([g], g.public_token == ^token)
    |> preload(:milestones)
    |> Repo.one()
  end

  def get_public_goal(_), do: nil

  @doc "The public page's path for a goal, or nil while it is off."
  def public_path(%Goal{public_token: nil}), do: nil
  def public_path(%Goal{public_token: token}), do: "/g/#{token}"

  # "public": true turns the page on (a new token unless it has one), false
  # turns it off. Turning it off and on again gives a new link.
  defp put_public(changeset, attrs, goal) do
    case Map.get(attrs, "public") do
      on when on in [true, "true"] ->
        if goal.public_token, do: changeset, else: Ecto.Changeset.put_change(changeset, :public_token, new_token())

      off when off in [false, "false"] ->
        Ecto.Changeset.put_change(changeset, :public_token, nil)

      _ ->
        changeset
    end
  end

  defp new_token, do: 18 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  # -- budget and deadline -----------------------------------------------------

  @warn_at [50, 80]

  @doc """
  Check the goal of a run against its budget before an LLM call. `:ok`, or
  `{:over, %{goal:, spent:, budget:}}` once its runs have spent the budget.
  On the way, the first check past 50% and past 80% writes a `budget`
  entry, so the log and the page show the warning.
  """
  def check_budget(nil), do: :ok

  def check_budget(goal_id) when is_integer(goal_id) do
    case Repo.get(Goal, goal_id) do
      %Goal{status: "active", budget_usd: %Decimal{} = budget} = goal ->
        spent = spend(goal).usd
        pct = spent |> Decimal.div(budget) |> Decimal.mult(100) |> Decimal.to_float()
        warn(goal, pct, spent, budget)

        if Decimal.compare(spent, budget) != :lt,
          do: {:over, %{goal: goal, spent: spent, budget: budget}},
          else: :ok

      _ ->
        :ok
    end
  end

  defp warn(goal, pct, spent, budget) do
    for threshold <- @warn_at, pct >= threshold, pct < 100 do
      unless Repo.exists?(
               from e in Entry,
                 where: e.goal_id == ^goal.id and e.kind == "budget" and fragment("(?->>'threshold')::int", e.data) == ^threshold
             ) do
        Repo.insert!(
          Entry.changeset(%Entry{}, %{
            goal_id: goal.id,
            kind: "budget",
            data: %{
              "threshold" => threshold,
              "spent_usd" => num(spent),
              "budget_usd" => num(budget),
              "message" => "#{threshold}% of the budget spent ($#{money(spent)} of $#{money(budget)})"
            }
          })
        )
      end
    end

    :ok
  end

  @doc "The message a run fails with when its goal is over budget."
  def budget_message(%{spent: spent, budget: budget}) do
    "Goal budget reached: spent $#{money(spent)} of $#{money(budget)}. " <>
      "The goal is paused until someone raises its budget or resumes it."
  end

  @doc "Pause the goal because its budget is spent, and log it."
  def pause_for_budget(%{goal: goal, spent: spent, budget: budget}) do
    Repo.insert!(
      Entry.changeset(%Entry{}, %{
        goal_id: goal.id,
        kind: "budget",
        data: %{"threshold" => 100, "spent_usd" => num(spent), "budget_usd" => num(budget), "message" => "Budget spent; goal paused"}
      })
    )

    set_status(goal, "paused", "budget_exceeded")
  end

  @doc """
  Mark every open goal whose deadline has passed `missed`. Called minutely
  by `Norns.Workers.TriggerScheduler`. Returns how many.
  """
  def expire_due(now \\ DateTime.utc_now()) do
    Goal
    |> where([g], g.status in ^Goal.open_statuses() and not is_nil(g.deadline) and g.deadline <= ^now)
    |> Repo.all()
    |> Enum.count(fn goal -> match?({:ok, _}, set_status(goal, "missed", "deadline passed")) end)
  end

  @doc """
  How a trigger's run should start for `subagent_id`, given its goal:
  `:skip` while the goal is paused (a scheduled run would work without it
  and spend outside its budget), `:fresh` when the active goal starts each
  scheduled run in a new conversation, else `:as_is`.
  """
  def trigger_start(subagent_id) do
    case open_goal(subagent_id) do
      %Goal{status: "paused"} -> :skip
      %Goal{status: "active", fresh_runs: true, id: id} -> {:fresh, id}
      _ -> :as_is
    end
  end

  defp money(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)

  # -- descriptions ------------------------------------------------------------

  @doc """
  The goal as the model and the envelope see it: plain JSON-able data.
  """
  def describe(%Goal{} = goal, opts \\ []) do
    milestones = if Ecto.assoc_loaded?(goal.milestones), do: goal.milestones, else: []
    # The envelope leaves out what changes on its own (spend, days left), so
    # the prompt it goes into stays the same between goal updates and the
    # worker's prompt cache holds. goal_read has them.
    stable? = Keyword.get(opts, :stable, false)
    spent = if goal.budget_usd && not stable?, do: spend(goal).usd

    %{
      "id" => goal.id,
      "title" => goal.title,
      "target" => goal.target,
      "done_when" => goal.done_when || [],
      "status" => goal.status,
      "status_note" => goal.status_note,
      "note_version" => goal.note_version,
      "started_at" => iso(goal.started_at),
      "deadline" => iso(goal.deadline),
      "days_left" => if(stable?, do: nil, else: days_left(goal.deadline)),
      "fresh_runs" => goal.fresh_runs,
      "rollover_at" => goal.rollover_at,
      "milestones" => milestones |> Enum.reject(&(&1.status == "dropped")) |> Enum.map(&describe_milestone/1)
    }
    |> put_some("metric", describe_metric(goal))
    |> put_some("checked", if(goal.checker_subagent_id, do: true))
    |> put_some("review_cron", goal.review_cron)
    |> put_some("budget", if(goal.budget_usd, do: %{"usd" => num(goal.budget_usd), "spent_usd" => num(spent)}))
    |> then(&if(stable?, do: &1 |> Map.delete("days_left") |> drop_spent(), else: &1))
  end

  defp drop_spent(%{"budget" => budget} = d), do: Map.put(d, "budget", Map.delete(budget, "spent_usd"))
  defp drop_spent(d), do: d

  @doc "The goal for an LLM task's envelope, or nil when the subagent has no active goal."
  def envelope(nil), do: nil
  def envelope(%Goal{status: "active"} = goal), do: describe(goal, stable: true)
  def envelope(_), do: nil

  defp describe_metric(%Goal{metric: nil}), do: nil

  defp describe_metric(%Goal{metric: metric, metric_value: value}) do
    %{
      "name" => metric["name"],
      "unit" => metric["unit"],
      "target" => metric["target"],
      "direction" => metric["direction"] || "up",
      "value" => value
    }
  end

  def describe_milestone(%Milestone{} = m) do
    %{"id" => m.id, "title" => m.title, "status" => m.status}
    |> put_some("check", m.check)
    |> put_some("due_at", iso(m.due_at))
    |> put_some("completed_at", iso(m.completed_at))
    |> put_some("evidence", m.evidence)
    |> put_some("needs_approval", if(m.needs_approval, do: true))
    |> put_some("check_result", m.check_result)
  end

  def describe_entry(%Entry{} = e) do
    %{"kind" => e.kind, "at" => iso(e.inserted_at), "data" => e.data}
    |> put_some("run_id", e.run_id)
    |> put_some("by", e.by)
  end

  defp days_left(nil), do: nil

  defp days_left(%DateTime{} = deadline) do
    seconds = DateTime.diff(deadline, DateTime.utc_now())
    Float.round(seconds / 86_400, 1)
  end

  # -- helpers -----------------------------------------------------------------

  @doc false
  def reload(%Goal{id: id}), do: Goal |> preload(:milestones) |> Repo.get!(id)

  defp broadcast(%Goal{} = goal) do
    Phoenix.PubSub.broadcast(Norns.PubSub, "goals:#{goal.agent_id}", {:goal_updated, goal.id})
    Phoenix.PubSub.broadcast(Norns.PubSub, "goal:#{goal.id}", {:goal_updated, goal.id})
    goal
  end

  defp insert_entry(repo, goal, kind, data, opts) do
    %Entry{}
    |> Entry.changeset(%{
      goal_id: goal.id,
      kind: kind,
      data: data,
      run_id: opts[:run_id],
      tool_call_id: opts[:tool_call_id],
      by: opts[:by]
    })
    |> repo.insert()
  end

  defp insert_milestones(_repo, _goal, [], _from), do: {:ok, []}

  defp insert_milestones(repo, goal, milestones, from) do
    existing = Repo.one(from m in Milestone, where: m.goal_id == ^goal.id, select: count(m.id))

    if existing + length(milestones) > @max_milestones do
      {:error, "a goal can have at most #{@max_milestones} milestones"}
    else
      milestones
      |> Enum.with_index(from)
      |> Enum.reduce_while({:ok, []}, fn {attrs, position}, {:ok, acc} ->
        %Milestone{}
        |> Milestone.changeset(Map.merge(attrs, %{"goal_id" => goal.id, "position" => position}))
        |> repo.insert()
        |> case do
          {:ok, m} -> {:cont, {:ok, acc ++ [m]}}
          {:error, cs} -> {:halt, {:error, changeset_message(cs)}}
        end
      end)
    end
  end

  defp drop_milestones(repo, goal, ids, opts \\ [])
  defp drop_milestones(_repo, _goal, [], _opts), do: {:ok, []}

  defp drop_milestones(repo, goal, ids, opts) do
    milestones = Enum.filter(reload(goal).milestones, &(&1.id in ids))
    missing = ids -- Enum.map(milestones, & &1.id)

    cond do
      missing != [] ->
        {:error, "no milestone #{Enum.join(missing, ", ")} on this goal"}

      opts[:pending_only] && Enum.any?(milestones, &(&1.status != "pending")) ->
        {:error, "only pending milestones can be dropped"}

      true ->
        Enum.reduce_while(milestones, {:ok, []}, fn m, {:ok, acc} ->
          case m |> Milestone.changeset(%{status: "dropped"}) |> repo.update() do
            {:ok, m} -> {:cont, {:ok, acc ++ [m]}}
            {:error, cs} -> {:halt, {:error, changeset_message(cs)}}
          end
        end)
    end
  end

  defp next_position(%Goal{id: id}) do
    (Repo.one(from m in Milestone, where: m.goal_id == ^id, select: max(m.position)) || -1) + 1
  end

  defp parse_milestones(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn
      title, {:ok, acc} when is_binary(title) and title != "" ->
        {:cont, {:ok, acc ++ [%{"title" => title}]}}

      %{} = m, {:ok, acc} ->
        m = stringify(m)

        with title when is_binary(title) and title != "" <- m["title"],
             {:ok, due} <- parse_time(m["due_at"]) do
          {:cont, {:ok, acc ++ [%{"title" => title, "check" => m["check"], "due_at" => due, "needs_approval" => m["needs_approval"] == true}]}}
        else
          {:error, _} = error -> {:halt, error}
          _ -> {:halt, {:error, "each milestone needs a title"}}
        end

      _, _ ->
        {:halt, {:error, "milestones must be a list of objects with a title"}}
    end)
  end

  defp parse_milestones(_), do: {:error, "milestones must be a list"}

  defp parse_ids(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      id, {:ok, acc} when is_integer(id) ->
        {:cont, {:ok, acc ++ [id]}}

      id, {:ok, acc} when is_binary(id) ->
        case Integer.parse(id) do
          {n, ""} -> {:cont, {:ok, acc ++ [n]}}
          _ -> {:halt, {:error, "milestone ids must be integers"}}
        end

      _, _ ->
        {:halt, {:error, "milestone ids must be integers"}}
    end)
  end

  defp parse_ids(_), do: {:error, "milestone ids must be a list"}

  defp parse_time(nil), do: {:ok, nil}
  defp parse_time(%DateTime{} = dt), do: {:ok, dt}

  defp parse_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(s) do
          {:ok, d} -> {:ok, DateTime.new!(d, ~T[00:00:00], "Etc/UTC")}
          _ -> {:error, "due_at must be an ISO 8601 date or time"}
        end
    end
  end

  defp parse_time(_), do: {:error, "due_at must be an ISO 8601 date or time"}

  defp optional_text(args, key, max) do
    case args[key] do
      nil -> {:ok, nil}
      "" -> {:ok, nil}
      s when is_binary(s) and byte_size(s) <= max -> {:ok, s}
      s when is_binary(s) -> {:error, "#{key} is too long (max #{max} bytes); keep it short and current"}
      _ -> {:error, "#{key} must be text"}
    end
  end

  defp required_text(args, key, max) do
    case optional_text(args, key, max) do
      {:ok, nil} -> {:error, "#{key} is required: say what shows the check passed"}
      other -> other
    end
  end

  defp stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp num(nil), do: nil
  defp num(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_float()

  @doc false
  def changeset_message(%Ecto.Changeset{} = cs) do
    cs
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc -> String.replace(acc, "%{#{k}}", to_string(v)) end)
    end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(List.wrap(msgs), ", ")}" end)
  end

  def changeset_message(other), do: to_string(other)
end
