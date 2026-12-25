defmodule Norns.Runs do
  @moduledoc """
  Context for durable workflow runs and their event logs.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runtime.Event
  alias Norns.Runtime.EventValidator
  alias Norns.Runs.{Run, RunEvent}

  # The advisory lock namespace for appending to one run's log.
  @append_lock_class 7_301

  def get_run(id), do: Repo.get(Run, id) |> Repo.preload(:conversation)
  def get_run!(id), do: Repo.get!(Run, id) |> Repo.preload(:conversation)

  @doc """
  A run of `account_id` that the agent scope `agents` may see. Anything else,
  another account's run included, is `{:error, :not_found}`.
  """
  def fetch_run(account_id, id, agents \\ :all) do
    with {:ok, id} <- cast_id(id),
         %Run{account_id: ^account_id} = run <- get_run(id),
         true <- Norns.Agents.allowed?(agents, run.agent_id) do
      {:ok, run}
    else
      _ -> {:error, :not_found}
    end
  end

  defp cast_id(id) when is_integer(id), do: {:ok, id}

  defp cast_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp cast_id(_), do: :error

  @doc """
  Tell an agent's pages that one of its runs moved: started, stepped, waited,
  finished. Pages subscribed to `agent_topic/1` reload what they show rather
  than read the payload, so it carries only which run and subagent.
  """
  def broadcast_activity(%Run{agent_id: agent_id} = run, event) when not is_nil(agent_id) do
    Phoenix.PubSub.broadcast(Norns.PubSub, agent_topic(agent_id), {:run_activity, %{event: event, run_id: run.id, subagent_id: run.subagent_id}})
  end

  def broadcast_activity(_run, _event), do: :ok

  def agent_topic(agent_id), do: "realm:#{agent_id}:runs"

  @doc """
  An agent's running and waiting runs, oldest first, with their subagents.
  """
  def active_runs(account_id, agent_id) do
    Repo.all(
      from r in Run,
        where: r.account_id == ^account_id and r.agent_id == ^agent_id and r.status in ["running", "waiting"],
        order_by: [asc: r.id],
        preload: [:subagent]
    )
  end

  @doc """
  The runs this one launched, oldest first.
  """
  def child_runs(run_id) do
    Repo.all(from r in Run, where: r.parent_run_id == ^run_id, order_by: [asc: r.id])
  end

  @doc """
  Whether this run still has a child going.

  Independent of the parent process's own bookkeeping, which is the point:
  a child recorded as running or waiting is positive evidence that nothing
  disconnected, and it survives the parent losing track of the task.
  """
  def live_children?(run_id) do
    Repo.exists?(
      from r in Run,
        where: r.parent_run_id == ^run_id and r.status in ["pending", "running", "waiting"]
    )
  end

  def list_runs(subagent_id) do
    Run
    |> where([r], r.subagent_id == ^subagent_id)
    |> order_by([r], desc: r.inserted_at)
    |> Repo.all()
  end

  @doc """
  The account's runs, newest first.

  Options: `:limit` (default 50), `:status`, `:subagent_id`, `:outcome` (a
  label, `:any` or `:none`; see `Norns.Runs.Outcomes.filter/2`) and
  `:agents` (an agent scope, default `:all`), which narrow the query
  itself, and `:preload`. A client looking for the runs parked on `ask_human`
  asks for `status: "waiting"` rather than scanning the newest N by count.
  """
  def list_runs_for_account(account_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    from(r in Run, as: :run)
    |> where([r], r.account_id == ^account_id)
    |> Norns.Agents.scope_query(Keyword.get(opts, :agents, :all))
    |> maybe_filter(:status, Keyword.get(opts, :status))
    |> maybe_filter(:subagent_id, Keyword.get(opts, :subagent_id))
    |> maybe_filter(:group_id, Keyword.get(opts, :group_id))
    |> Norns.Runs.Outcomes.filter(Keyword.get(opts, :outcome))
    |> order_by([r], desc: r.inserted_at)
    |> limit(^limit)
    |> preload(^Keyword.get(opts, :preload, []))
    |> Repo.all()
  end

  defp maybe_filter(query, _field, nil), do: query
  defp maybe_filter(query, field, value), do: where(query, [r], field(r, ^field) == ^value)

  @doc """
  Insert a run. `id:` inserts it under an id `reserve_run_id/0` handed out,
  so a write that must name the run before it exists (a steer's
  `run_superseded`) can.
  """
  def create_run(attrs, opts \\ []) do
    %Run{id: Keyword.get(opts, :id)}
    |> Run.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Take the run's append lock until the transaction this runs in commits.
  Every write to the run's log takes it; so does `end_run/4`, and so do the
  two sides that decide who owns an active run (`Norns.Runs.Cancel.end_orphan/3`
  and a process taking the run up), which is what keeps them apart.
  """
  def lock_run!(run_id), do: Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@append_lock_class, run_id])

  @doc "A fresh run id from the table's sequence, for `create_run(attrs, id: id)`."
  def reserve_run_id do
    %{rows: [[id]]} = Repo.query!("SELECT nextval(pg_get_serial_sequence('runs', 'id'))")
    id
  end

  @doc """
  The ids of a conversation's active runs (pending, running or waiting),
  oldest first. More than one is a conversation `Norns.Runs.ActiveRuns`
  reports, and nothing picks between them on its own.
  """
  def active_run_ids(nil), do: []

  def active_run_ids(conversation_id) do
    Repo.all(
      from r in Run,
        where: r.conversation_id == ^conversation_id and r.status in ["pending", "running", "waiting"],
        order_by: [asc: r.id],
        select: r.id
    )
  end

  def update_run(%Run{} = run, attrs) do
    run
    |> Run.changeset(attrs)
    |> Repo.update()
  end

  def append_event(%Run{} = run, attrs) do
    with {:ok, normalized} <- normalize_event(attrs) do
      Repo.transaction(fn ->
        # Appends to one run are serialized: the subagent process is not the
        # only writer (outcomes arrive through the API at any time), and two
        # writers reading the same max(sequence) would collide.
        Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@append_lock_class, run.id])
        sequence = next_sequence(run.id)

        params =
          normalized
          |> Map.put(:run_id, run.id)
          |> Map.put(:account_id, run.account_id)
          |> Map.put(:sequence, sequence)

        case %RunEvent{} |> RunEvent.changeset(params) |> Repo.insert() do
          {:ok, event} -> event
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)
      |> tap(&report_usage(run, &1))
    end
  end

  # Every logged model call goes to the operator's limits module
  # (`Norns.Limits.record_usage/1`), once, after it is committed: the
  # event id names the call, so a hosted operator can bill it exactly once.
  defp report_usage(run, {:ok, %RunEvent{event_type: type, payload: %{"usage" => usage} = payload} = event})
       when type in ["llm_response", "context_compacted"] and is_map(usage) do
    Norns.Limits.record_usage(%{
      account_id: run.account_id,
      agent_id: run.agent_id,
      run_id: run.id,
      event_id: event.id,
      step: payload["step"],
      model: payload["model"],
      usage: usage,
      shared_worker: payload["shared_worker"] == true,
      own_key: payload["own_key"] == true
    })
  end

  defp report_usage(_run, _result), do: :ok

  @doc """
  A fixed-size summary of what a run did. See `Norns.Runs.TraceSummary`.
  """
  defdelegate trace_summary(run_id), to: Norns.Runs.TraceSummary, as: :build

  @doc """
  What the run's LLM calls cost. See `Norns.Runs.Cost`. Sums usage per
  model in the database, so it reads one row per model, not every event.

  With `subagents: true`, the run's own calls plus those of every sub-agent
  run it launched, and theirs in turn.
  """
  def cost(%Run{} = run, opts \\ []) do
    run_ids =
      if Keyword.get(opts, :subagents, false),
        do: subquery(run_tree(run)),
        else: from(r in Run, where: r.id == ^run.id, select: %{id: r.id})

    RunEvent
    |> join(:inner, [e], t in subquery(run_ids), on: e.run_id == t.id)
    |> where([e], e.event_type in ["llm_response", "context_compacted"])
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
    |> Norns.Runs.Cost.of_usages()
  end

  @doc """
  The story of a request: `run_id` and every run it caused, through
  `origin_run_id` (launches and runs a tool started), all the way down,
  oldest first. Within the account; `[]` when the run isn't one of its.
  """
  def list_origin_tree(account_id, run_id) do
    root = from(r in Run, where: r.id == ^run_id and r.account_id == ^account_id, select: %{id: r.id})

    descendants =
      from(r in Run,
        join: t in "origin_tree",
        on: r.origin_run_id == t.id,
        where: r.account_id == ^account_id,
        select: %{id: r.id}
      )

    ids =
      {"origin_tree", Run}
      |> recursive_ctes(true)
      |> with_cte("origin_tree", as: ^union_all(root, ^descendants))
      |> select([t], t.id)

    Repo.all(from r in Run, where: r.id in subquery(ids), order_by: [asc: r.inserted_at, asc: r.id])
  end

  # The run and its descendants through parent_run_id, within its account.
  defp run_tree(%Run{id: run_id, account_id: account_id}) do
    root = from(r in Run, where: r.id == ^run_id, select: %{id: r.id})

    descendants =
      from(r in Run,
        join: t in "run_tree",
        on: r.parent_run_id == t.id,
        where: r.account_id == ^account_id,
        select: %{id: r.id}
      )

    {"run_tree", Run}
    |> recursive_ctes(true)
    |> with_cte("run_tree", as: ^union_all(root, ^descendants))
    |> select([t], %{id: t.id})
  end

  @doc """
  The models each run called, by run id, in the order each was first used.
  Read from `llm_request` and `llm_response` events; a run that made no LLM
  call is absent from the map.
  """
  def models_by_run([]), do: %{}

  def models_by_run(run_ids) when is_list(run_ids) do
    RunEvent
    |> where([e], e.run_id in ^run_ids)
    |> where([e], e.event_type in ["llm_request", "llm_response"])
    |> where([e], fragment("?->>'model' IS NOT NULL", e.payload))
    |> group_by([e], [e.run_id, fragment("?->>'model'", e.payload)])
    |> select([e], {e.run_id, fragment("?->>'model'", e.payload), min(e.sequence)})
    |> Repo.all()
    |> Enum.sort_by(fn {run_id, _model, first} -> {run_id, first} end)
    |> Enum.group_by(fn {run_id, _, _} -> run_id end, fn {_, model, _} -> model end)
  end

  @doc """
  The models a run's events name, in the order each was first used.
  """
  def models_in(events) do
    events
    |> Enum.filter(&(&1.event_type in ["llm_request", "llm_response"]))
    |> Enum.map(& &1.payload["model"])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  def list_events(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> order_by([e], asc: e.sequence)
    |> Repo.all()
  end

  @terminal_events ["run_completed", "run_failed", "run_superseded"]

  @doc """
  The event that ended the run, or nil while its log has none. The first
  one wins: `end_run/4` refuses to write a second.
  """
  def terminal_event(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id and e.event_type in @terminal_events)
    |> order_by([e], asc: e.sequence)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  End a run: append its terminal `event` and write `attrs` to its row in one
  transaction, and run `also` (given the updated run) inside it, so the log,
  the row and whatever `also` writes commit together or not at all. A crash
  before the commit leaves an active row with no end in its log, which
  recovery resumes; never an end in the log under an active row.

  `event` may be nil to write the row alone, for a row brought in line with
  an end already logged. `{:error, :ended}` when the log already has an end
  and `event` would be a second one. Returns `{:ok, result of also}`.
  """
  def end_run(%Run{} = run, event, attrs, also \\ & &1) do
    Repo.transaction(fn ->
      # The append lock, held to the commit, so two writers cannot both see
      # no end and both write one.
      Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@append_lock_class, run.id])

      with :ok <- if(event && terminal_event(run.id), do: {:error, :ended}, else: :ok),
           {:ok, _} <- if(event, do: append_event(run, event), else: {:ok, nil}),
           {:ok, run} <- update_run(run, attrs) do
        also.(run)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  The row fields the terminal `event` stands for: what the run's end wrote
  to its row, read back from its log.
  """
  def terminal_attrs(%RunEvent{event_type: "run_completed", payload: payload}),
    do: %{status: "completed", output: Norns.Runtime.Content.to_column(payload["output"]), failure_metadata: %{}}

  def terminal_attrs(%RunEvent{event_type: "run_failed", payload: payload}),
    do: %{status: "failed", failure_metadata: Map.put(payload, "schema_version", EventValidator.schema_version())}

  def terminal_attrs(%RunEvent{event_type: "run_superseded", payload: payload}),
    do: %{status: "superseded", superseded_by_run_id: payload["superseded_by_run_id"]}

  def find_duplicate_side_effect(run_id, idempotency_key) when is_binary(idempotency_key) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> where([e], e.event_type == "tool_result")
    |> where([e], fragment("?->>'idempotency_key' = ?", e.payload, ^idempotency_key))
    |> order_by([e], asc: e.sequence)
    |> limit(1)
    |> Repo.one()
  end

  def find_duplicate_side_effect(_run_id, _idempotency_key), do: nil

  @doc """
  The inner calls a code-mode program (`Norns.Tools.Code`) has made so far,
  read from the log: one entry per call, in `seq` order, with `name`,
  `arguments` and, once it has one, `result` and `is_error`. An entry
  without `result` is a call still out. An entry also carries the
  `idempotency_key` and `gard` its dispatch recorded, when it did.
  """
  def code_journal(run_id, parent_tool_call_id) when is_binary(parent_tool_call_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> where([e], e.event_type in ["tool_call", "tool_result"])
    |> where([e], fragment("?->>'parent_tool_call_id' = ?", e.payload, ^parent_tool_call_id))
    |> order_by([e], asc: e.sequence)
    |> Repo.all()
    |> Enum.reduce(%{}, fn %{event_type: type, payload: p} = event, acc ->
      seq = p["seq"]

      case type do
        "tool_call" ->
          entry =
            %{"seq" => seq, "tool_call_id" => p["tool_call_id"], "name" => p["name"], "arguments" => p["arguments"] || %{}}
            # Only a dispatch core recorded itself names the key and gard a
            # re-sent call goes out with.
            |> Map.merge(if(event.source == "system", do: Map.take(p, ["idempotency_key", "gard"]), else: %{}))

          Map.put_new(acc, seq, entry)

        "tool_result" ->
          Map.update(
            acc,
            seq,
            %{"seq" => seq, "tool_call_id" => p["tool_call_id"], "name" => p["name"], "arguments" => %{}, "result" => p["content"], "is_error" => p["is_error"] == true},
            &Map.merge(&1, %{"result" => p["content"], "is_error" => p["is_error"] == true})
          )
      end
    end)
    |> Map.values()
    |> Enum.filter(&is_integer(&1["seq"]))
    |> Enum.sort_by(& &1["seq"])
  end

  def last_checkpoint(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> where([e], e.event_type in ["checkpoint_saved", "checkpoint"])
    |> order_by([e], desc: e.sequence)
    |> limit(1)
    |> Repo.one()
  end

  # Outcomes are recorded after the run, about it; they are not where it stopped.
  def last_event(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id and e.event_type != "outcome")
    |> order_by([e], desc: e.sequence)
    |> limit(1)
    |> Repo.one()
  end

  def failure_inspector(%Run{} = run) do
    metadata = run.failure_metadata || %{}

    %{
      "error_class" => metadata["error_class"],
      "error_code" => metadata["error_code"],
      "retry_decision" => metadata["retry_decision"],
      "last_checkpoint" => summarize_event(last_checkpoint(run.id)),
      "last_event" => summarize_event(last_event(run.id))
    }
  end

  @doc """
  The question a run is currently parked on, or `nil` if it isn't waiting.

  Derived from the last `waiting_for_user` event rather than stored on the run,
  so it stays correct across replays.
  """
  def pending_question(%Run{status: "waiting"} = run) do
    RunEvent
    |> where([e], e.run_id == ^run.id)
    |> where([e], e.event_type == "waiting_for_user")
    |> order_by([e], desc: e.sequence)
    |> limit(1)
    |> Repo.one()
    |> case do
      nil ->
        nil

      event ->
        %{
          "question" => event.payload["question"],
          "tool_call_id" => event.payload["tool_call_id"],
          "question_id" => question_id(event.payload["step"], event.payload["tool_call_id"]),
          "asked_at" => event.inserted_at
        }
    end
  end

  def pending_question(%Run{}), do: nil

  @doc """
  A question's identity within its run: the step of the model turn that
  asked it and the call's `tool_call_id`. The id alone is the worker's, and
  some providers number calls per response, so a run's second question can
  reuse its first one's; a step is one model turn, so the pair cannot. It is
  derived, not stored, so a resumed run (which replays the step and re-logs
  the question) and events logged before it existed give the same answer.
  Opaque to clients. `nil` when either part is missing.
  """
  def question_id(step, tool_call_id) when is_integer(step) and is_binary(tool_call_id),
    do: "#{step}:#{tool_call_id}"

  def question_id(_step, _tool_call_id), do: nil

  @doc """
  Every question the run has parked on (`waiting_for_user` events), as
  `{question_id, tool_call_id}`, each once. A re-logged question after a
  resume is the same question. An event whose identity cannot be derived
  stands for a question of its own (`{nil, tool_call_id}`, once per event),
  so a caller relying on there being one question fails closed.
  """
  def questions(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id and e.event_type == "waiting_for_user")
    |> order_by([e], asc: e.sequence)
    |> select([e], {e.sequence, e.payload})
    |> Repo.all()
    |> Enum.map(fn {seq, p} -> {question_id(p["step"], p["tool_call_id"]), p["tool_call_id"], seq} end)
    |> Enum.uniq_by(fn {qid, _id, seq} -> qid || {:unknown, seq} end)
    |> Enum.map(fn {qid, id, _seq} -> {qid, id} end)
  end

  @doc "The `question_id`s of `questions/1`."
  def question_ids(run_id), do: Enum.map(questions(run_id), &elem(&1, 0))

  defp next_sequence(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> select([e], max(e.sequence))
    |> Repo.one()
    |> case do
      nil -> 1
      n -> n + 1
    end
  end

  defp normalize_event(%Event{} = event), do: EventValidator.validate(event)
  defp normalize_event(attrs) when is_map(attrs), do: EventValidator.validate(attrs)

  defp summarize_event(nil), do: nil

  defp summarize_event(event) do
    %{
      "sequence" => event.sequence,
      "event_type" => event.event_type,
      "payload" => event.payload,
      "inserted_at" => event.inserted_at
    }
  end
end
