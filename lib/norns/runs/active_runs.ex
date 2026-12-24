defmodule Norns.Runs.ActiveRuns do
  @moduledoc """
  At most one active run per conversation (`docs/run-recovery.md`).

  A run is active while it is `pending`, `running` or `waiting`. The partial
  unique index `runs_one_active_per_conversation` enforces it once it exists;
  until then, and before it can be built on a database that already broke
  the rule, `audit/0` finds the conversations with more than one active run
  and `reconcile/1` ends all but one of them.

  The audit proposes, per conversation, one run to keep:

    1. the run a live subagent process holds, if any;
    2. else the newest `running` or `waiting` run;
    3. else the newest run (all `pending`).

  Reconciling is a dry run unless called with `apply: true` and the plans an
  operator reviewed (`plans:`); nothing chooses a winner unseen. Applied,
  every other run is ended with a `run_failed` event, policy code
  `orphaned_duplicate`, through `Runs.end_run/4`. It leaves a run alone
  when:

    * the row is already terminal (someone else ended it): `:already_ended`;
    * a live process now holds it: `:live_owner`;
    * its log already has an end under an active row: the row is brought in
      line with that end and no event is written (`:row_aligned`).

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
  End the duplicates in `plans:`, the result of an earlier `audit/0` that
  someone reviewed. Without `apply: true` it is a dry run, and audits
  afresh when given no plans; `apply: true` without plans is
  `{:error, :plans_required}`.

  Returns `{:ok, %{dry_run?, conversations, ended, skipped}}`: `ended` and
  `skipped` are `{run_id, reason}` lists; a dry run lists what it would end
  under `ended` with reason `:would_end`.
  """
  def reconcile(opts \\ []) do
    apply? = Keyword.get(opts, :apply, false)

    # Applying ends runs, so it takes the plans an operator reviewed in a
    # dry run and applies exactly those: no winner is chosen unseen. Every
    # run in them is read again before it is ended.
    case {apply?, Keyword.fetch(opts, :plans)} do
      {true, :error} -> {:error, :plans_required}
      {_, {:ok, plans}} -> run_plans(plans, apply?)
      {false, :error} -> run_plans(audit(), false)
    end
  end

  defp run_plans(plans, apply?) do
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
  # finds an ended log and settles on it (`Process.settle_ended_run`)
  # rather than running on under an ended row.
  defp end_unheld(run_id, keep_id) do
    run = Repo.get!(Run, run_id)

    # Every end since `Runs.end_run/4` logs its event with its row, so a run
    # ended after this read is caught there as `:ended`.
    if run.status in @active, do: end_active(run, keep_id), else: {:skip, :already_ended}
  end

  defp end_active(run, keep_id) do
    run_id = run.id

    payload =
      error()
      |> Errors.to_metadata()
      |> Map.put("retry_decision", "terminal")
      |> Map.put("kept_run_id", keep_id)

    {:ok, event} = Events.run_failed(payload)
    attrs = %{status: "failed", failure_metadata: Map.put(payload, "schema_version", EventValidator.schema_version())}

    # `Runs.end_run/4` holds the run's append lock to the commit; the row is
    # read again under it, so a run ended since the audit is left alone.
    case Runs.end_run(run, event, attrs, fn _ended -> :ok end) do
      {:ok, :ok} ->
        notify(Repo.get!(Run, run_id))
        {:ok, :ended}

      {:error, :ended} ->
        align_row(run_id)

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
      {:ok, :row_aligned}
    else
      {:skip, :already_ended}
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
