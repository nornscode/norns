defmodule Norns.Runs.ActiveRuns do
  @moduledoc """
  At most one active run per conversation (`docs/run-recovery.md`).

  A run is active while it is `pending`, `running` or `waiting`. The partial
  unique index `runs_one_active_per_conversation` enforces it once it exists;
  until then, and before it can be built on a database that already broke
  the rule, `audit/0` finds the conversations with more than one active run
  and `reconcile/1` ends all but one of them.

  Reconciling is a dry run unless called with `apply: true`. For each
  conversation it keeps one run:

    1. the run a live subagent process holds, if any;
    2. else the newest `running` or `waiting` run;
    3. else the newest run (all `pending`).

  Every other run is ended with a `run_failed` event, policy code
  `orphaned_duplicate`, in one transaction with its row, under the run's
  append lock. Before it writes, it reads the row and log again under that
  lock and leaves the run alone when:

    * the row is already terminal (someone else ended it): `:already_ended`;
    * a live process now holds it: `:live_owner`;
    * its log already has an end under an active row: the row is brought in
      line with that end and no event is written (`:row_aligned`).

  So a second reconcile changes nothing, and a run is never ended twice.

  The terminal write follows the `Runs.end_run/4` contract from the
  durable-transitions work (event and row in one transaction, the first end
  wins); it moves onto that function once it is on main.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runs
  alias Norns.Runs.{Run, RunEvent}
  alias Norns.Runtime.{Errors, Events, EventValidator}
  alias Norns.Subagents.Registry

  @active ["pending", "running", "waiting"]
  @terminal_events ["run_completed", "run_failed", "run_superseded"]
  # Same namespace as `Runs.append_event/2`.
  @append_lock_class 7_301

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
  entry: `%{conversation_id, runs, keep, end}` where `runs` are the active
  runs oldest first (with `live?`), `keep` the run reconcile would keep and
  `end` the ones it would end.
  """
  def audit do
    duplicate_conversation_ids()
    |> Enum.map(&plan_for/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc "How many conversations break the rule. 0 means the index can be built."
  def duplicate_count, do: length(duplicate_conversation_ids())

  @doc """
  End the duplicates `audit/0` finds, or those in `plans:` (an earlier
  audit). A dry run unless `apply: true`.

  Returns `{:ok, %{dry_run?, conversations, ended, skipped}}`: `ended` and
  `skipped` are `{run_id, reason}` lists; a dry run lists what it would end
  under `ended` with reason `:would_end`.
  """
  def reconcile(opts \\ []) do
    apply? = Keyword.get(opts, :apply, false)
    # The plans an operator reviewed in a dry run, to apply exactly those;
    # every run in them is read again before it is ended.
    plans = Keyword.get_lazy(opts, :plans, &audit/0)

    {ended, skipped} =
      for plan <- plans, run_id <- plan.end, reduce: {[], []} do
        {ended, skipped} ->
          if apply? do
            case end_duplicate(run_id, plan.keep) do
              {:ok, reason} -> {[{run_id, reason} | ended], skipped}
              {:skip, reason} -> {ended, [{run_id, reason} | skipped]}
            end
          else
            {[{run_id, :would_end} | ended], skipped}
          end
      end

    {:ok,
     %{
       dry_run?: not apply?,
       conversations: length(plans),
       ended: Enum.reverse(ended),
       skipped: Enum.reverse(skipped)
     }}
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
          order_by: [asc: r.id],
          preload: :conversation
      )

    if length(runs) > 1 do
      runs = Enum.map(runs, &Map.put(&1, :live?, holder(&1) == :held))
      keep = choose_keeper(runs)

      %{
        conversation_id: conversation_id,
        runs: Enum.map(runs, &Map.take(&1, [:id, :status, :inserted_at, :live?])),
        keep: keep.id,
        end: for(r <- runs, r.id != keep.id, do: r.id)
      }
    end
  end

  defp choose_keeper(runs) do
    Enum.find(runs, & &1.live?) ||
      runs |> Enum.filter(&(&1.status in ["running", "waiting"])) |> List.last() ||
      List.last(runs)
  end

  # Whether the live process registered for the run's conversation holds
  # it: `:held`, `:free`, or `:unknown` when the process does not answer
  # (busy in a callback, or dying), which counts as held for ending a run.
  # Never called under a run's append lock: a process holding the run may
  # be waiting on that lock, and would not answer.
  defp holder(%Run{} = run) do
    key = (run.conversation && run.conversation.key) || "default"

    case Registry.lookup(run.account_id, run.subagent_id, key) do
      :error ->
        :free

      {:ok, pid} ->
        try do
          if Norns.Subagents.Process.get_state(pid).run_id == run.id, do: :held, else: :free
        catch
          :exit, _ -> :unknown
        end
    end
  end

  # -- End one duplicate --

  defp end_duplicate(run_id, keep_id) do
    run = Repo.get!(Run, run_id) |> Repo.preload(:conversation)

    if run.status in @active and holder(run) != :free do
      {:skip, :live_owner}
    else
      end_unheld(run_id, keep_id)
    end
  end

  # A process that resumes the run between the check above and this write
  # finds an ended log (the durable-transitions resume settles it) rather
  # than an active run under it.
  defp end_unheld(run_id, keep_id) do
    result =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@append_lock_class, run_id])
        run = Repo.get!(Run, run_id) |> Repo.preload(:conversation)

        cond do
          run.status not in @active ->
            {:skip, :already_ended}

          ended = terminal_event(run.id) ->
            {:ok, _} = Runs.update_run(run, terminal_attrs(ended))
            {:ok, :row_aligned, nil}

          true ->
            payload =
              error()
              |> Errors.to_metadata()
              |> Map.put("retry_decision", "terminal")
              |> Map.put("kept_run_id", keep_id)

            {:ok, event} = Events.run_failed(payload)
            {:ok, _} = Runs.append_event(run, event)

            {:ok, run} =
              Runs.update_run(run, %{
                status: "failed",
                failure_metadata: Map.put(payload, "schema_version", EventValidator.schema_version())
              })

            {:ok, :ended, run}
        end
      end)

    case result do
      {:ok, {:ok, :ended, run}} ->
        notify(run)
        {:ok, :ended}

      {:ok, {:ok, reason, _}} ->
        {:ok, reason}

      {:ok, {:skip, reason}} ->
        {:skip, reason}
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

  defp terminal_event(run_id) do
    Repo.one(
      from e in RunEvent,
        where: e.run_id == ^run_id and e.event_type in @terminal_events,
        order_by: [asc: e.sequence],
        limit: 1
    )
  end

  defp terminal_attrs(%RunEvent{event_type: "run_completed", payload: p}),
    do: %{status: "completed", output: Norns.Runtime.Content.to_column(p["output"]), failure_metadata: %{}}

  defp terminal_attrs(%RunEvent{event_type: "run_failed", payload: p}),
    do: %{status: "failed", failure_metadata: Map.put(p, "schema_version", EventValidator.schema_version())}

  defp terminal_attrs(%RunEvent{event_type: "run_superseded", payload: p}),
    do: %{status: "superseded", superseded_by_run_id: p["superseded_by_run_id"]}
end
