defmodule Norns.Runs do
  @moduledoc """
  Context for durable workflow runs and their event logs.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Runtime.Event
  alias Norns.Runtime.EventValidator
  alias Norns.Runs.{Run, RunEvent}

  def get_run(id), do: Repo.get(Run, id) |> Repo.preload(:conversation)
  def get_run!(id), do: Repo.get!(Run, id) |> Repo.preload(:conversation)

  @doc """
  A run of `tenant_id` that the realm scope `realms` may see. Anything else,
  another tenant's run included, is `{:error, :not_found}`.
  """
  def fetch_run(tenant_id, id, realms \\ :all) do
    with {:ok, id} <- cast_id(id),
         %Run{tenant_id: ^tenant_id} = run <- get_run(id),
         true <- Norns.Realms.allowed?(realms, run.realm_id) do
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
  Tell a realm's pages that one of its runs moved: started, stepped, waited,
  finished. Pages subscribed to `realm_topic/1` reload what they show rather
  than read the payload, so it carries only which run and agent.
  """
  def broadcast_activity(%Run{realm_id: realm_id} = run, event) when not is_nil(realm_id) do
    Phoenix.PubSub.broadcast(Norns.PubSub, realm_topic(realm_id), {:run_activity, %{event: event, run_id: run.id, agent_id: run.agent_id}})
  end

  def broadcast_activity(_run, _event), do: :ok

  def realm_topic(realm_id), do: "realm:#{realm_id}:runs"

  @doc """
  A realm's running and waiting runs, oldest first, with their agents.
  """
  def active_runs(tenant_id, realm_id) do
    Repo.all(
      from r in Run,
        where: r.tenant_id == ^tenant_id and r.realm_id == ^realm_id and r.status in ["running", "waiting"],
        order_by: [asc: r.id],
        preload: [:agent]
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

  def list_runs(agent_id) do
    Run
    |> where([r], r.agent_id == ^agent_id)
    |> order_by([r], desc: r.inserted_at)
    |> Repo.all()
  end

  @doc """
  The tenant's runs, newest first.

  Options: `:limit` (default 50), `:status`, `:agent_id` and `:realms` (a
  realm scope, default `:all`), which narrow the query itself, and
  `:preload`. A client looking for the runs parked on `ask_human`
  asks for `status: "waiting"` rather than scanning the newest N by count.
  """
  def list_runs_for_tenant(tenant_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    Run
    |> where([r], r.tenant_id == ^tenant_id)
    |> Norns.Realms.scope_query(Keyword.get(opts, :realms, :all))
    |> maybe_filter(:status, Keyword.get(opts, :status))
    |> maybe_filter(:agent_id, Keyword.get(opts, :agent_id))
    |> order_by([r], desc: r.inserted_at)
    |> limit(^limit)
    |> preload(^Keyword.get(opts, :preload, []))
    |> Repo.all()
  end

  defp maybe_filter(query, _field, nil), do: query
  defp maybe_filter(query, field, value), do: where(query, [r], field(r, ^field) == ^value)

  def create_run(attrs) do
    %Run{}
    |> Run.changeset(attrs)
    |> Repo.insert()
  end

  def update_run(%Run{} = run, attrs) do
    run
    |> Run.changeset(attrs)
    |> Repo.update()
  end

  def append_event(%Run{} = run, attrs) do
    with {:ok, normalized} <- normalize_event(attrs) do
      Repo.transaction(fn ->
        sequence = next_sequence(run.id)

        params =
          normalized
          |> Map.put(:run_id, run.id)
          |> Map.put(:tenant_id, run.tenant_id)
          |> Map.put(:sequence, sequence)

        case %RunEvent{} |> RunEvent.changeset(params) |> Repo.insert() do
          {:ok, event} -> event
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)
    end
  end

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
  oldest first. Within the tenant; `[]` when the run isn't one of its.
  """
  def list_origin_tree(tenant_id, run_id) do
    root = from(r in Run, where: r.id == ^run_id and r.tenant_id == ^tenant_id, select: %{id: r.id})

    descendants =
      from(r in Run,
        join: t in "origin_tree",
        on: r.origin_run_id == t.id,
        where: r.tenant_id == ^tenant_id,
        select: %{id: r.id}
      )

    ids =
      {"origin_tree", Run}
      |> recursive_ctes(true)
      |> with_cte("origin_tree", as: ^union_all(root, ^descendants))
      |> select([t], t.id)

    Repo.all(from r in Run, where: r.id in subquery(ids), order_by: [asc: r.inserted_at, asc: r.id])
  end

  # The run and its descendants through parent_run_id, within its tenant.
  defp run_tree(%Run{id: run_id, tenant_id: tenant_id}) do
    root = from(r in Run, where: r.id == ^run_id, select: %{id: r.id})

    descendants =
      from(r in Run,
        join: t in "run_tree",
        on: r.parent_run_id == t.id,
        where: r.tenant_id == ^tenant_id,
        select: %{id: r.id}
      )

    {"run_tree", Run}
    |> recursive_ctes(true)
    |> with_cte("run_tree", as: ^union_all(root, ^descendants))
    |> select([t], %{id: t.id})
  end

  def list_events(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> order_by([e], asc: e.sequence)
    |> Repo.all()
  end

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

  def last_checkpoint(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
    |> where([e], e.event_type in ["checkpoint_saved", "checkpoint"])
    |> order_by([e], desc: e.sequence)
    |> limit(1)
    |> Repo.one()
  end

  def last_event(run_id) do
    RunEvent
    |> where([e], e.run_id == ^run_id)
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
          "asked_at" => event.inserted_at
        }
    end
  end

  def pending_question(%Run{}), do: nil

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
