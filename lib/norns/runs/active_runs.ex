defmodule Norns.Runs.ActiveRuns do
  @moduledoc """
  At most one active run per conversation (`docs/run-recovery.md`).

  A run is active while it is `pending`, `running` or `waiting`. The partial
  unique index `runs_one_active_per_conversation` enforces it once it exists;
  until then, and before it can be built on a database that already broke
  the rule, `audit/0` finds the conversations with more than one active run
  and `reconcile/1` ends all but one of them.

  A row whose log already has an end (`run_completed`, `run_failed`,
  `run_superseded`) is finished whatever its status says: the audit lists
  it under `align`, and it is never a candidate to keep. Among the runs
  still unfinished the audit proposes one to keep:

    1. the run a live subagent process holds (`Registry.run_holder/1`);
    2. else the newest `running` or `waiting` run;
    3. else the newest run (all `pending`).

  Reconciling is a dry run unless called with `apply: true` and the plans an
  operator reviewed (`plans:`); nothing chooses a winner unseen. Applied, a
  plan first brings its `align` rows in line with their logged end, without
  writing to the log. Then it reads the keeper again: if the keeper has
  ended since the audit, the plan is stale, and its other runs are left
  as they are (`:stale_plan`). Otherwise every other unfinished run is ended
  with a `run_failed` event, policy code `orphaned_duplicate`, through
  `Runs.Cancel.end_orphan/3`. A run is left alone when its row is already
  terminal (`:already_ended`), or when a live process holds it
  (`:live_owner`, checked under the run's lock).

  So a second reconcile changes nothing, and a run is never ended twice.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs
  alias Norns.Runs.Run
  alias Norns.Runtime.{Errors, Events, EventValidator}
  alias Norns.Subagents.Registry

  @active ["pending", "running", "waiting"]

  @index "runs_one_active_per_conversation"
  @message "Ended by reconciliation: another run is active in this conversation"

  def active_statuses, do: @active
  def index_name, do: @index

  @doc """
  The index, as SQL. `concurrently: true` for a migration on a live table
  (outside a transaction); without it for a test inside one.
  """
  def create_index_sql(opts \\ []) do
    concurrently = if Keyword.get(opts, :concurrently, false), do: " CONCURRENTLY", else: ""

    "CREATE UNIQUE INDEX#{concurrently} IF NOT EXISTS #{@index} ON runs (conversation_id) " <>
      "WHERE status IN (#{Enum.map_join(@active, ", ", &"'#{&1}'")})"
  end

  @doc "Whether the index exists but is invalid (a concurrent build that failed)."
  def invalid_index? do
    %{rows: rows} =
      Repo.query!(
        "SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = $1 AND NOT i.indisvalid",
        [@index]
      )

    rows != []
  end

  def drop_index_sql(opts \\ []) do
    concurrently = if Keyword.get(opts, :concurrently, false), do: " CONCURRENTLY", else: ""
    "DROP INDEX#{concurrently} IF EXISTS #{@index}"
  end

  @doc "The error a reconciled duplicate fails with."
  def error, do: Errors.classify({:policy, :orphaned_duplicate, @message})

  @doc """
  The conversations that have more than one active run. Read-only. Each
  entry: `%{conversation_id, runs, align, keep, end}` where `runs` are the
  active runs oldest first (with `live?` and `logged_end`), `align` the rows
  whose log already ended, `keep` the unfinished run reconcile would keep
  (nil when none is) and `end` the unfinished ones it would end.
  """
  def audit do
    duplicate_conversation_ids()
    |> Enum.map(&plan_for/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc "How many conversations break the rule. 0 means the index can be built."
  def duplicate_count, do: length(duplicate_conversation_ids())

  @doc """
  End the duplicates in `plans:`, the result of an earlier `audit/0` that
  someone reviewed. Without `apply: true` it is a dry run, and audits
  afresh when given no plans; `apply: true` without plans is
  `{:error, :plans_required}`.

  Returns `{:ok, %{dry_run?, conversations, aligned, ended, skipped}}`,
  each a list of `{run_id, reason}`; a dry run lists what it would do with
  `:would_align` and `:would_end`. `apply:` must be `true` or `false`:
  anything else is `{:error, {:invalid_apply, value}}`, and nothing is
  read or written.
  """
  def reconcile(opts \\ []) do
    # Applying ends runs, so it takes the plans an operator reviewed in a
    # dry run and applies exactly those: no winner is chosen unseen. Every
    # run in them is read again before it is ended.
    case {Keyword.get(opts, :apply, false), Keyword.fetch(opts, :plans)} do
      {apply?, _} when not is_boolean(apply?) -> {:error, {:invalid_apply, apply?}}
      {true, :error} -> {:error, :plans_required}
      {apply?, {:ok, plans}} -> run_plans(plans, apply?, opts)
      {false, :error} -> run_plans(audit(), false, opts)
    end
  end

  defp run_plans(plans, apply?, opts) do
    {aligned, ended, skipped} =
      Enum.reduce(plans, {[], [], []}, fn plan, {aligned, ended, skipped} ->
        if apply? do
          {a, e, sk} = apply_plan(plan, opts)
          {aligned ++ a, ended ++ e, skipped ++ sk}
        else
          {aligned ++ Enum.map(plan.align, &{&1, :would_align}), ended ++ Enum.map(plan.end, &{&1, :would_end}), skipped}
        end
      end)

    {:ok, %{dry_run?: not apply?, conversations: length(plans), aligned: aligned, ended: ended, skipped: skipped}}
  end

  # Rows whose log already ended are brought in line first: they were never
  # candidates to keep. Then the keeper is read again: a plan whose keeper
  # has ended since the audit is stale, and ends nothing.
  defp apply_plan(plan, opts) do
    aligned = Enum.map(plan.align, &{&1, align_row(&1)})

    {ended, skipped} =
      cond do
        plan.end == [] ->
          {[], []}

        not unfinished?(plan.keep) ->
          {[], Enum.map(plan.end, &{&1, :stale_plan})}

        true ->
          Enum.reduce(plan.end, {[], []}, fn run_id, {ended, skipped} ->
            case end_duplicate(run_id, plan.keep, opts) do
              {:ok, reason} -> {ended ++ [{run_id, reason}], skipped}
              {:skip, reason} -> {ended, skipped ++ [{run_id, reason}]}
            end
          end)
      end

    {aligned, ended, skipped}
  end

  defp unfinished?(nil), do: false

  defp unfinished?(run_id) do
    match?(%Run{status: status} when status in @active, Repo.get(Run, run_id)) and is_nil(Runs.terminal_event(run_id))
  end

  @doc """
  Whether a changeset failed on the index: a second active run in a
  conversation. The caller answers `:busy`.
  """
  def conflict?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn
      {:conversation_id, {_msg, opts}} -> opts[:constraint] == :unique and opts[:constraint_name] == @index
      _ -> false
    end)
  end

  def conflict?(_), do: false

  # -- Plan --

  defp duplicate_conversation_ids do
    Repo.all(
      from r in Run,
        where: r.status in @active and not is_nil(r.conversation_id),
        group_by: r.conversation_id,
        having: count(r.id) > 1,
        order_by: r.conversation_id,
        select: r.conversation_id
    )
  end

  defp plan_for(conversation_id) do
    runs =
      Repo.all(
        from r in Run,
          where: r.conversation_id == ^conversation_id and r.status in @active,
          order_by: [asc: r.id]
      )

    if length(runs) > 1 do
      runs =
        Enum.map(runs, fn run ->
          logged = Runs.terminal_event(run.id)

          run
          |> Map.put(:live?, match?({:ok, _}, Registry.run_holder(run.id)))
          |> Map.put(:logged_end, logged && logged.event_type)
        end)

      # A row whose log has already ended is finished: it is brought in line,
      # never kept, so it cannot cost the one run still under way.
      {logged, unfinished} = Enum.split_with(runs, & &1.logged_end)
      keep = if length(unfinished) > 1, do: choose_keeper(unfinished), else: List.first(unfinished)

      %{
        conversation_id: conversation_id,
        runs: Enum.map(runs, &Map.take(&1, [:id, :status, :inserted_at, :live?, :logged_end])),
        align: Enum.map(logged, & &1.id),
        keep: keep && keep.id,
        end: for(r <- unfinished, r.id != (keep && keep.id), do: r.id)
      }
    end
  end

  defp choose_keeper(runs) do
    Enum.find(runs, & &1.live?) ||
      runs |> Enum.filter(&(&1.status in ["running", "waiting"])) |> List.last() ||
      List.last(runs)
  end

  # -- End one duplicate --

  # `Cancel.end_orphan/3` checks, under the run's lock, that no live
  # process has claimed the run, so a run a process holds or has just taken
  # up is never ended under it.
  defp end_duplicate(run_id, keep_id, opts) do
    run = Repo.get!(Run, run_id)
    # A test seam: what happens between the plan's checks and the write.
    if before_end = Keyword.get(opts, :before_end), do: before_end.(run_id, keep_id)

    if run.status in @active, do: end_unheld(run, keep_id), else: {:skip, :already_ended}
  end

  # The keeper is checked again under its lock, in the same transaction that
  # ends the loser, so it cannot finish between the check and the write and
  # leave the conversation with no run under way. Both locks are taken in ID
  # order, as every writer that holds two of them takes them (a steer locks
  # the old run before its successor).
  defp end_unheld(run, keep_id) do
    payload =
      error()
      |> Errors.to_metadata()
      |> Map.put("retry_decision", "terminal")
      |> Map.put("kept_run_id", keep_id)

    {:ok, event} = Events.run_failed(payload)
    attrs = %{status: "failed", failure_metadata: Map.put(payload, "schema_version", EventValidator.schema_version())}

    Repo.transaction(fn ->
      for id <- Enum.sort([run.id, keep_id]), do: Runs.lock_run!(id)
      unless unfinished?(keep_id), do: Repo.rollback(:stale_plan)

      case Norns.Runs.Cancel.end_orphan(run, event, attrs) do
        {:ok, ended} -> ended
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      # Told only once the end has committed.
      {:ok, ended} ->
        notify(ended)
        {:ok, :ended}

      {:error, :held} ->
        {:skip, :live_owner}

      {:error, :ended} ->
        case align_row(run.id) do
          :row_aligned -> {:ok, :row_aligned}
          other -> {:skip, other}
        end

      {:error, reason} ->
        {:skip, reason}
    end
  end

  # The log already has an end: the row follows it, and nothing is written
  # to the log. A row already terminal is left as it is.
  defp align_row(run_id) do
    run = Repo.get!(Run, run_id)

    if run.status in @active do
      {:ok, _} = Runs.end_run(run, nil, Runs.terminal_attrs(Runs.terminal_event(run_id)))
      :row_aligned
    else
      :already_ended
    end
  end

  # In-node listeners only: a parent waiting on this run as its child, the
  # subagent channel, the dashboard. No webhook or connection reply goes out
  # for a run nobody has been watching for a long time.
  defp notify(run) do
    notification = %{error: @message, subagent_id: run.subagent_id, run_id: run.id}
    Phoenix.PubSub.broadcast(Norns.PubSub, "agent:#{run.subagent_id}", {:error, notification})
    Runs.broadcast_activity(run, :error)
  end
end
