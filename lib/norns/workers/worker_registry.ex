defmodule Norns.Workers.WorkerRegistry do
  @moduledoc """
  Tracks connected workers and their capabilities. Dispatches LLM tasks
  and tool tasks to workers, routes results back to waiting subagent processes.

  Also holds the declarations of serverless workers (`Norns.Workers.ServerlessWorker`):
  workers that are asleep until woken. Their declared tools are advertised
  alongside connected workers' tools, and a task that finds no connected
  worker is queued as usual and then wakes the sleeping worker that
  declared it. The woken worker joins the channel like any other, and the
  queue flushes to it on register.
  """

  use GenServer

  require Logger

  alias Norns.Tools.Tool
  alias Norns.Workers.{ServerlessWorker, TaskQueue, Wake}

  # Total tries for one tool call, across every worker that takes it. A task
  # that outlives three of them is more likely to be the reason they died
  # than a victim of it.
  @max_tool_attempts 3

  # A woken worker gets this long to connect before the queue is checked and
  # it is woken again. Long enough for a cold start, short enough that a
  # dropped wake does not cost the task much of its 5-minute queue life.
  # Overridable (`:norns, :wake_cooldown_ms`) so tests need not wait.
  defp wake_cooldown_ms, do: Application.get_env(:norns, :wake_cooldown_ms, 30_000)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # -- Public API --

  @doc """
  Register a worker with its tool definitions, capabilities, and optional gard.

  `features` are protocol options the worker supports beyond what it can
  serve; today only `:message_cache` (it keeps the history it was last sent
  per run, so LLM tasks can carry the change instead of the list).

  `agents` is the agent scope it serves (`:all` or agent ids): it is offered
  to, and takes tasks from, only runs of those agents. The worker channel
  always passes it; `:all` when left out.

  `{:shared, key_scope}` makes it a shared worker: it serves the Agents set
  to `workers: "shared"` that `key_scope` covers, and no others, not even
  while an Agent's own worker is away. The registry keeps that list
  current (`refresh_shared/1`).
  """
  def register_worker(account_id, worker_id, channel_pid, tools, opts \\ []) do
    capabilities = Keyword.get(opts, :capabilities, [:tools])
    gard = Keyword.get(opts, :gard)
    features = Keyword.get(opts, :features, [])
    agents = Keyword.get(opts, :agents, :all)

    GenServer.call(
      __MODULE__,
      {:register, account_id, worker_id, channel_pid, tools, capabilities, gard, features, agents}
    )
  end

  @doc """
  Re-read which of the account's Agents shared workers serve, after one is
  created, switched between `"own"` and `"shared"`, archived or restored.
  Work queued for an Agent that a shared worker now serves goes to it.
  """
  def refresh_shared(account_id) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:refresh_shared, account_id})
    :ok
  end

  @doc """
  Remove a worker. Pass the terminating `channel_pid` so a late `terminate`
  from a connection that has already been replaced by a reconnect is ignored
  instead of evicting the healthy new worker.
  """
  def unregister_worker(account_id, worker_id, channel_pid \\ nil) do
    GenServer.cast(__MODULE__, {:unregister, account_id, worker_id, channel_pid})
  end

  @doc """
  Get all tools from connected workers for an account, as %Tool{} structs.

  Without `gard:`, the no-gard workers' tools. With it, that gard's workers'
  tools plus the no-gard workers' tools, the gard winning on a name
  collision — so `read_file` in a gard still goes to the gard. Each tool is
  tagged with the gard it will be dispatched to (`Tool.gard`), which is how
  a gard-bound run can call the account-wide service workers' tools without
  a gard's tools ever being served from outside it. A no-gard caller never
  sees a gard's tools. The list advertised to the LLM must only contain
  tools dispatch can actually reach.

  With `agent:`, only the tools of workers that serve that agent. Without
  it, every agent's, shared workers' included (the account-wide view a tools
  page or an agent builder wants). `agent: nil` is a run with no agent and
  sees what such a run can be dispatched to.

  An agent is never offered two definitions of one name: when workers
  serving it advertise different ones (`conflicting_tools/2`), that name is
  left out until they agree, since a call could land on either.
  """
  def available_tools(account_id, opts \\ []) do
    GenServer.call(
      __MODULE__,
      {:available_tools, account_id, Keyword.get(opts, :gard), Keyword.get(opts, :agent, :any)}
    )
  end

  @doc """
  The tool names that workers serving `agent:` advertise with different
  definitions (description, schema, pack or side effect), among the
  workers dispatch would reach for `gard:`. Such a tool is not offered, and
  a call to it is refused. Empty without an agent: different Agents' workers
  never meet in dispatch, so their differing `now` tools are no conflict.
  """
  def conflicting_tools(account_id, opts \\ []) do
    case Keyword.get(opts, :agent) do
      nil ->
        []

      agent ->
        GenServer.call(
          __MODULE__,
          {:conflicting_tools, account_id, Keyword.get(opts, :gard), agent}
        )
    end
  end

  @doc """
  Mark a worker as draining: it keeps the tasks already in flight to it and
  is expected to finish them, but is skipped by dispatch from now on. A
  worker sends this when it is shutting down cleanly, then leaves once its
  in-flight tasks are done. New tasks that would have gone to it queue
  (or go to another matching worker), so a connector restarted under a
  supervisor loses nothing.
  """
  def drain_worker(account_id, worker_id) do
    GenServer.cast(__MODULE__, {:drain, account_id, worker_id})
  end

  @doc """
  Declare a serverless worker: what it offers and where to wake it. Its
  tools are advertised from now on, and tasks for them wake it. Re-declaring
  the same worker replaces the declaration.
  """
  def register_serverless_worker(%ServerlessWorker{} = worker) do
    GenServer.call(__MODULE__, {:register_serverless, worker})
  end

  @doc "Withdraw a serverless declaration. A connected incarnation is untouched."
  def unregister_serverless_worker(account_id, worker_id) do
    GenServer.cast(__MODULE__, {:unregister_serverless, account_id, worker_id})
  end

  @doc """
  Every serverless worker declared for an account, awake or not, as
  `%{worker_id:, capabilities:, tools:, tool_count:, packs:, awake:, last_woken_at:}`.

  The complement of `connected_workers/1`: a declared worker that is asleep
  holds no connection, so it appears only here. `awake` says whether a
  dispatchable incarnation is connected right now; `last_woken_at` is when
  this node last sent it a wake, or nil if it never has.
  """
  def serverless_workers(account_id) do
    GenServer.call(__MODULE__, {:serverless_workers, account_id})
  end

  @doc "Kick every worker claiming `gard_id` — used when the gard is destroyed."
  def kick_gard_workers(account_id, gard_id) do
    GenServer.cast(__MODULE__, {:kick_gard_workers, account_id, gard_id})
  end

  @doc "Check if any worker with LLM capability is available for an account (or :default)."
  def llm_available?(account_id) do
    GenServer.call(__MODULE__, {:llm_available?, account_id})
  end

  @doc """
  Workers currently connected for an account, as
  `%{worker_id:, capabilities:, tools:, tool_count:, packs:, gard:, draining:, serverless:, connected_at:}`.

  Lets a caller tell "no tools because nothing is connected" apart from "no
  tools because none were registered" — different problems with different fixes.
  """
  def connected_workers(account_id) do
    GenServer.call(__MODULE__, {:connected_workers, account_id})
  end

  @doc """
  Dispatch an LLM task to a worker with LLM capability.

  Gard-strict like tool dispatch: LLM calls are stateless, but the
  worker's LLM credentials are not — a gard deployment's API key must
  not silently serve other runs, and a lone gard worker half-serving a
  plain run (LLM works, tools hang) is worse than queueing it whole.

  `delta: {channel_pid, delta}` offers the change since the last task in
  place of `task.messages`; it is used only if the worker chosen is that
  connection and it caches history (`Norns.Subagents.HistoryDelta`).

  Returns `{:ok, task_id, %{worker: pid | nil, caches?: boolean}}`: which
  connection took the task (nil when queued) and whether it keeps history,
  so the caller knows what to offer next time.
  """
  def dispatch_llm_task(account_id, task, opts \\ []) do
    from_pid = Keyword.get(opts, :from_pid, self())
    gard = Keyword.get(opts, :gard)
    delta = Keyword.get(opts, :delta)
    agent = Keyword.get(opts, :agent)
    GenServer.call(__MODULE__, {:dispatch_llm, account_id, task, from_pid, gard, delta, agent})
  end

  @doc """
  Dispatch a tool task to a connected worker. `agent:` is the run's agent:
  only a worker serving it takes the task.
  """
  def dispatch_task(account_id, tool_name, input, opts \\ []) do
    GenServer.call(__MODULE__, {:dispatch, account_id, tool_name, input, opts})
  end

  @doc "Block until a result arrives for a task."
  def await_result(task_id, timeout \\ 300_000) do
    receive do
      {:task_result, ^task_id, result} -> result
      # Backward compat
      {:tool_result, ^task_id, result} -> result
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc "Deliver a result from a worker."
  def deliver_result(task_id, payload) do
    GenServer.cast(__MODULE__, {:deliver_result, task_id, payload})
  end

  @doc """
  Send the answers to `task_ids` to `pid` instead of the caller, for the
  tasks still out that the caller dispatched. Returns the ids moved. A
  subagent process stopping idle uses it to leave the LLM calls it gave up
  on to `Norns.Subagents.LateUsage`.
  """
  def redirect(_task_ids, nil), do: []
  def redirect([], _pid), do: []
  def redirect(task_ids, pid), do: GenServer.call(__MODULE__, {:redirect, task_ids, pid})

  # -- Callbacks --

  @impl true
  def init(_opts) do
    state = %{
      workers: %{},
      pending: %{},
      # {account_id, worker_id} => %{worker: %ServerlessWorker{}, last_wake_at: monotonic ms | nil}
      serverless: %{},
      # {account_id, tool_name} => how many tasks for that tool the account has
      # dispatched. Drives round-robin selection among the workers that take
      # it, so a fleet shares the load instead of the first-registered
      # worker taking everything.
      rotation: %{}
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:register_serverless, worker}, _from, state) do
    key = {worker.account_id, worker.worker_id}
    # A re-declaration (edit, boot replay) keeps the wake bookkeeping: the
    # cooldown still applies, and "last woken" is still true. On a fresh
    # boot there is no previous entry, so the row's persisted value seeds it.
    previous = Map.get(state.serverless, key, %{})

    entry = %{
      worker: worker,
      last_wake_at: previous[:last_wake_at],
      last_woken_at: previous[:last_woken_at] || worker.last_woken_at
    }

    state = put_in(state.serverless[key], entry)

    # Work may already be waiting for what this worker declares — a task
    # dispatched before the declaration, or one left over from a boot.
    {:reply, :ok, wake_if_queued(state, key)}
  end

  @impl true
  def handle_call(
        {:register, account_id, worker_id, channel_pid, tools, capabilities, gard, features,
         agents},
        _from,
        state
      ) do
    key = {account_id, worker_id}

    # A registration under a key that already holds a worker means a reconnect
    # (the worker crashed and came back). Stop monitoring the dead incarnation;
    # the fresh connection has no memory of what was in flight to it.
    state = demonitor_existing(state, key)

    ref = Process.monitor(channel_pid)

    {agents, shared} =
      case agents do
        {:shared, key_scope} ->
          {{:shared, Norns.Agents.shared_ids(account_id, key_scope)}, key_scope}

        agents ->
          {agents, nil}
      end

    worker = %{
      channel_pid: channel_pid,
      tools: tools,
      capabilities: capabilities,
      features: features,
      monitor_ref: ref,
      account_id: account_id,
      gard: gard,
      agents: agents,
      # A shared worker's key scope, from which `agents` is recomputed.
      shared: shared,
      draining: false,
      connected_at: DateTime.utc_now()
    }

    state = put_in(state.workers[key], worker)

    # Reclaim *after* the new incarnation is registered, so the tasks its
    # predecessor was holding can be re-dispatched to it rather than queued
    # behind a worker that is already here.
    state = reclaim_worker_tasks(state, key)

    state = flush_to(state, key, worker, agents)

    {:reply, :ok, state}
  end

  def handle_call({:available_tools, account_id, gard, agent}, _from, state) do
    # The gard's own workers' tools first, so they win the dedup by name;
    # then the no-gard workers' tools, each tagged nil because that is the
    # worker dispatch will reach them on. For a no-gard caller the two
    # halves are the same half.
    conflicts =
      if agent in [nil, :any], do: MapSet.new(), else: MapSet.new(conflicts(state, account_id, gard, agent))

    tools =
      [gard, nil]
      |> Enum.uniq()
      |> Enum.flat_map(fn g ->
        state
        |> tool_defs_serving(account_id, g, agent)
        |> Enum.map(fn tool_def ->
          %Tool{
            name: tool_name(tool_def),
            description: tool_def["description"] || "",
            input_schema: tool_def["input_schema"] || %{},
            source: {:remote, account_id},
            side_effect?: tool_def["side_effect"] || false,
            gard: g,
            pack: tool_def["pack"],
            credentials: credential_names(tool_def["credentials"])
          }
        end)
      end)
      |> Enum.uniq_by(& &1.name)
      |> Enum.reject(&MapSet.member?(conflicts, &1.name))

    {:reply, tools, state}
  end

  def handle_call({:conflicting_tools, account_id, gard, agent}, _from, state) do
    {:reply, conflicts(state, account_id, gard, agent), state}
  end

  def handle_call({:connected_workers, account_id}, _from, state) do
    workers =
      state.workers
      |> Enum.filter(fn {{tid, _}, w} -> tid == account_id and Process.alive?(w.channel_pid) end)
      |> Enum.map(fn {{_tid, worker_id} = key, w} ->
        %{
          worker_id: worker_id,
          capabilities: w.capabilities,
          tools: Enum.map(w.tools, &tool_name/1),
          tool_count: length(w.tools),
          packs: packs_of(w.tools),
          gard: w.gard,
          agents: agents_out(w.agents),
          shared: w.shared != nil,
          draining: w.draining,
          serverless: Map.has_key?(state.serverless, key),
          connected_at: w.connected_at
        }
      end)

    {:reply, workers, state}
  end

  def handle_call({:serverless_workers, account_id}, _from, state) do
    workers =
      state.serverless
      |> Enum.filter(fn {{tid, _}, _} -> tid == account_id end)
      |> Enum.map(fn {key, %{worker: w, last_woken_at: woken}} ->
        %{
          worker_id: w.worker_id,
          capabilities: Enum.map(w.capabilities, &String.to_existing_atom/1),
          tools: ServerlessWorker.tool_names(w),
          tool_count: length(w.tools),
          packs: packs_of(w.tools),
          agents: ServerlessWorker.agents(w),
          awake: connected?(state, key),
          last_woken_at: woken
        }
      end)

    {:reply, workers, state}
  end

  def handle_call({:llm_available?, account_id}, _from, state) do
    available =
      Enum.any?(state.workers, fn {{tid, _}, w} ->
        (tid == account_id or tid == :default) and :llm in w.capabilities
      end) or
        Enum.any?(state.serverless, fn {{tid, _}, %{worker: w}} ->
          tid == account_id and "llm" in w.capabilities
        end)

    {:reply, available, state}
  end

  def handle_call({:redirect, task_ids, to}, {caller, _}, state) do
    moved = Enum.filter(task_ids, &match?(%{from_pid: ^caller}, state.pending[&1]))
    pending = Enum.reduce(moved, state.pending, fn id, acc -> put_in(acc[id].from_pid, to) end)
    {:reply, moved, %{state | pending: pending}}
  end

  def handle_call({:dispatch_llm, account_id, task, from_pid, gard, delta, agent}, _from, state) do
    {worker, state} =
      pick_worker(state, account_id, "__llm__", preferred_worker(delta), fn w ->
        :llm in w.capabilities and w.gard == gard and serves_agent?(w, agent) and dispatchable?(w)
      end)

    case worker do
      {key, w} ->
        task_id = generate_task_id()
        payload = task |> Map.put(:task_id, task_id) |> with_delta(delta, w)

        push_to_worker(w.channel_pid, {:llm_task, payload})

        pending = %{from_pid: from_pid, account_id: account_id, type: :llm, worker_key: key}
        state = put_in(state.pending[task_id], pending)

        {:reply, {:ok, task_id, %{worker: w.channel_pid, caches?: caches_history?(w)}}, state}

      nil ->
        # No LLM worker available — queue it, and wake one that could take it
        task_id = generate_task_id()

        TaskQueue.enqueue(account_id, %{
          task_id: task_id,
          tool_name: "__llm__",
          input: task,
          from_pid: from_pid,
          gard: gard,
          agent: agent
        })

        {:reply, {:ok, task_id, %{worker: nil, caches?: false}},
         wake_for(state, account_id, gard, agent, "__llm__")}
    end
  end

  def handle_call({:dispatch, account_id, tool_name, input, opts}, _from, state) do
    task = %{
      task_id: generate_task_id(),
      account_id: account_id,
      tool_name: tool_name,
      input: input,
      from_pid: Keyword.get(opts, :from_pid, self()),
      subagent_id: Keyword.get(opts, :subagent_id),
      run_id: Keyword.get(opts, :run_id),
      # Who the run acts for (Norns.Runs.Caller), so a tool can act as that
      # person or refuse to.
      caller: Keyword.get(opts, :caller) || %{},
      gard: Keyword.get(opts, :gard),
      agent: Keyword.get(opts, :agent),
      # The same call re-dispatched after a worker dies carries the same key.
      # A worker that has already done the side effect answers from what it
      # kept instead of doing it again.
      idempotency_key: Keyword.get(opts, :idempotency_key),
      # Stand-ins for the credentials the subagent's tools may use
      # (Norns.Credentials): useless outside the gateway.
      credentials: Keyword.get(opts, :credentials) || %{},
      # The subagent's settings for this tool's pack
      # (`Norns.Subagents.ToolPolicy`), so a shared worker scopes itself
      # per subagent. Set by the definition, never by the model.
      settings: Keyword.get(opts, :settings) || %{},
      # `{:pack, pack}`: the pack the call was allowed by and configured
      # for; only a worker serving the tool under it may take the task
      # (`pack_ok?/2`). nil: any worker serving the tool.
      expect_pack: Keyword.get(opts, :expect_pack),
      attempts: 1
    }

    {:reply, {:ok, task.task_id}, place_tool_task(state, task)}
  end

  @impl true
  def handle_cast({:refresh_shared, account_id}, state) do
    state =
      state.workers
      |> Enum.filter(fn {{tid, _}, w} -> tid == account_id and w.shared != nil end)
      |> Enum.reduce(state, fn {key, w}, acc ->
        {:shared, before} = w.agents
        now = Norns.Agents.shared_ids(account_id, w.shared)
        acc = put_in(acc.workers[key].agents, {:shared, now})

        case now -- before do
          added when added != [] and not w.draining ->
            flush_to(acc, key, acc.workers[key], {:shared, added})

          _ ->
            acc
        end
      end)

    {:noreply, state}
  end

  def handle_cast({:unregister, account_id, worker_id, channel_pid}, state) do
    key = {account_id, worker_id}

    case state.workers[key] do
      %{channel_pid: stored_pid, monitor_ref: ref} = worker
      when is_nil(channel_pid) or stored_pid == channel_pid ->
        Process.demonitor(ref, [:flush])
        Logger.info("Worker #{worker_id} unregistered from tenant #{account_id}")
        mark_gard_disconnected(worker)

        state = %{state | workers: Map.delete(state.workers, key)}
        # Fail this worker's in-flight tasks so subagents retry instead of hanging
        # until the task timeout. Precise per-worker reclaim leaves any other
        # worker on the same account untouched.
        {:noreply, reclaim_worker_tasks(state, key)}

      _stale_or_missing ->
        # No worker under this key, or a late terminate from a connection that
        # has already been replaced by a reconnect — don't evict the new worker.
        {:noreply, state}
    end
  end

  def handle_cast({:unregister_serverless, account_id, worker_id}, state) do
    {:noreply, %{state | serverless: Map.delete(state.serverless, {account_id, worker_id})}}
  end

  def handle_cast({:drain, account_id, worker_id}, state) do
    key = {account_id, worker_id}

    case state.workers[key] do
      nil ->
        {:noreply, state}

      worker ->
        Logger.info("Worker #{worker_id} draining (tenant #{account_id})")
        {:noreply, put_in(state.workers[key], %{worker | draining: true})}
    end
  end

  def handle_cast({:deliver_result, task_id, payload}, state) do
    case Map.pop(state.pending, task_id) do
      {%{from_pid: pid} = info, pending} ->
        result =
          case payload do
            # LLM result — pass through the full map, marked when one of the
            # account's shared workers served it (its model key is the
            # operator's, so a hosted operator bills for it).
            %{"status" => "ok", "content" => _} = full ->
              {:ok, mark_shared(full, state.workers[Map.get(info, :worker_key)])}

            # Tool result. `duplicate` is the worker saying it recognised the
            # idempotency key and answered from the result it kept, rather
            # than doing the side effect a second time.
            %{"status" => "ok", "result" => result, "duplicate" => true} ->
              {:ok, result, :duplicate}

            %{"status" => "ok", "result" => result} ->
              {:ok, result}

            # A code-mode program stopped at calls to tools
            # (`Norns.Tools.Code`): core runs them and sends the program back.
            %{"status" => "paused", "calls" => calls} when is_list(calls) and calls != [] ->
              {:paused, calls}

            %{"status" => "error", "error" => error} ->
              {:error, error}

            _ ->
              {:error, "invalid result payload"}
          end

        warn_if_owner_gone(pid, task_id, info, result)
        send(pid, {:task_result, task_id, result})
        {:noreply, %{state | pending: pending}}

      {nil, _} ->
        Logger.warning("Received result for unknown task: #{task_id}")
        {:noreply, state}
    end
  end

  def handle_cast({:kick_gard_workers, account_id, gard_id}, state) do
    state.workers
    |> Enum.filter(fn {{tid, _}, w} -> tid == account_id and w.gard == gard_id end)
    |> Enum.each(fn {_, w} -> send(w.channel_pid, :gard_destroyed) end)

    # The channel stops itself, which runs its terminate → unregister → the
    # normal disconnect cascade (task reclaim, mark_disconnected no-op since
    # the gard is already destroyed).
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.workers, fn {_, w} -> w.monitor_ref == ref end) do
      {{account_id, worker_id} = key, worker} ->
        Logger.info("Worker #{worker_id} disconnected from tenant #{account_id}")
        mark_gard_disconnected(worker)
        state = %{state | workers: Map.delete(state.workers, key)}

        # Fail this worker's in-flight tasks — the subagent retry policy re-dispatches
        {:noreply, reclaim_worker_tasks(state, key)}

      nil ->
        {:noreply, state}
    end
  end

  # The cooldown after a wake has passed. If the worker still is not here and
  # work is still queued for it, wake it again; the queue's own stale sweep
  # is what ends this if the worker never comes.
  def handle_info({:rewake, key}, state) do
    {:noreply, wake_if_queued(state, key)}
  end

  # -- Helpers --

  # A task found no connected worker and was queued. Wake a sleeping worker
  # that declared the tool (or `"__llm__"` capability) for this account, if
  # one exists, is not already connected, and was not woken moments ago.
  defp wake_for(state, account_id, gard, agent, tool_name) do
    state.serverless
    |> Enum.filter(fn {{tid, _}, %{worker: w}} ->
      tid == account_id and gard == nil and serves?(w, tool_name) and
        serves_agent?(ServerlessWorker.agents(w), agent)
    end)
    |> Enum.reduce(state, fn {key, _}, acc -> maybe_wake(acc, key) end)
  end

  # Wake `key` if anything in its account's queue is for it.
  defp wake_if_queued(state, key) do
    case state.serverless[key] do
      nil ->
        state

      %{worker: w} ->
        {account_id, _} = key

        queued? =
          account_id
          |> TaskQueue.peek()
          |> Enum.any?(fn task ->
            Map.get(task, :gard) == nil and serves?(w, task.tool_name) and
              serves_agent?(ServerlessWorker.agents(w), Map.get(task, :agent))
          end)

        if queued?, do: maybe_wake(state, key), else: state
    end
  end

  defp maybe_wake(state, key) do
    %{worker: w, last_wake_at: last} = state.serverless[key]
    now = System.monotonic_time(:millisecond)

    cond do
      connected?(state, key) ->
        state

      last != nil and now - last < wake_cooldown_ms() ->
        state

      true ->
        Logger.info("Waking serverless worker #{w.worker_id} (tenant #{w.account_id})")
        Wake.wake_async(w)
        Process.send_after(self(), {:rewake, key}, wake_cooldown_ms())

        # Monotonic for the cooldown, wall clock for whoever asks when. The
        # wall-clock time is also written to the row so it outlives a restart.
        woken_at = DateTime.utc_now()
        persist_woken_at(w, woken_at)

        update_in(state.serverless[key], fn entry ->
          %{entry | last_wake_at: now, last_woken_at: woken_at}
        end)
    end
  end

  # Best-effort, off the registry process, like mark_gard_disconnected: the
  # registry holds every worker connection and must not die on a database
  # hiccup. The in-memory copy is already updated; this is the durable one.
  defp persist_woken_at(%ServerlessWorker{} = w, at) do
    Task.Supervisor.start_child(Norns.TaskSupervisor, fn ->
      try do
        Norns.Workers.ServerlessWorkers.mark_woken(w.account_id, w.worker_id, at)
      rescue
        e -> Logger.warning("failed to record wake of #{w.worker_id}: #{Exception.message(e)}")
      catch
        :exit, reason ->
          Logger.warning("failed to record wake of #{w.worker_id}: #{inspect(reason)}")
      end
    end)

    :ok
  end

  defp connected?(state, key) do
    case state.workers[key] do
      nil -> false
      worker -> dispatchable?(worker)
    end
  end

  defp serves?(%ServerlessWorker{} = w, "__llm__"), do: "llm" in w.capabilities

  defp serves?(%ServerlessWorker{} = w, tool_name),
    do: tool_name in ServerlessWorker.tool_names(w)

  # Put a tool task on a worker, or in the queue if none can take it.
  #
  # One function for all three ways a task is placed — first dispatch, flush
  # after a worker connects, and re-dispatch after one dies — so a task keeps
  # its identity across every one of them. The `task_id` is what the waiting
  # subagent process correlates on, and the `idempotency_key` is what lets a
  # worker recognise a call it already ran.
  #
  # Strict gard equality (nil == nil, "a" == "a"): no-gard runs never grab a
  # gard-bound worker (stolen dispatch), gard tasks never fall through to a
  # no-gard worker (filesystem state leakage). `task.gard` is the gard of
  # the *tool*, not of the run: a gard-bound run calling a no-gard worker's
  # tool dispatches it with gard nil, decided where the tool was offered
  # (`available_tools`). Resolving there rather than here is what keeps a
  # gard's `read_file` from landing on a service worker that happens to
  # serve the same name while the gard's worker is reconnecting — the task
  # waits for its gard instead. The :default-account fallback in pick_worker
  # only ever holds no-gard workers, so it can only fire when gard is nil.
  #
  # A task that names its pack (`expect_pack`) takes only a worker serving
  # the tool under that pack. One that serves it under another is refused
  # the task, and the call fails closed (`reject_pack/2`) rather than wait
  # for a worker that may never come.
  defp place_tool_task(state, task) do
    serving = fn w ->
      dispatchable?(w) and w.gard == task.gard and serves_agent?(w, Map.get(task, :agent)) and
        Enum.any?(w.tools, &(tool_name(&1) == task.tool_name))
    end

    {worker, state} =
      pick_worker(state, task.account_id, task.tool_name, nil, &(serving.(&1) and pack_ok?(task, &1)))

    other_pack? =
      worker == nil and
        Enum.any?(state.workers, fn {{tid, _}, w} -> tid in [task.account_id, :default] and serving.(w) end)

    case worker do
      _ when other_pack? ->
        reject_pack(task)
        state

      {key, w} ->
        push_to_worker(w.channel_pid, {:push_tool_task, task_payload(task)})

        put_in(state.pending[task.task_id], %{
          from_pid: task.from_pid,
          account_id: task.account_id,
          type: :tool,
          worker_key: key,
          task: task
        })

      nil ->
        TaskQueue.enqueue(task.account_id, task)
        wake_for(state, task.account_id, task.gard, Map.get(task, :agent), task.tool_name)
    end
  end

  defp pack_ok?(task, worker) do
    case Map.get(task, :expect_pack) do
      {:pack, pack} -> Enum.any?(worker.tools, &(tool_name(&1) == task.tool_name and tool_def_pack(&1) == pack))
      _ -> true
    end
  end

  defp tool_def_pack(%{"pack" => pack}), do: pack
  defp tool_def_pack(_tool_def), do: nil

  defp reject_pack(%{expect_pack: {:pack, pack}} = task) do
    send(
      task.from_pid,
      {:task_result, task.task_id,
       {:error, "#{task.tool_name} is no longer served in the #{pack || "no"} pack it was allowed by, so the call was not sent."}}
    )
  end

  # Hand a worker the queued tasks it can take: its tools', and LLM tasks if
  # it serves them, for runs of `agents` (its scope, or the part of it that
  # was just added).
  defp flush_to(state, key, worker, agents) do
    %{
      account_id: account_id,
      channel_pid: channel_pid,
      tools: tools,
      capabilities: capabilities,
      gard: gard
    } = worker

    state =
      tools
      |> Enum.map(&tool_name/1)
      |> Enum.reduce(state, fn name, acc ->
        account_id
        # Gard-strict flush: a queued gard-bound task must never flush to a
        # worker in a different gard (or no gard) — that would silently break
        # the affinity invariant right when the run resumes.
        |> TaskQueue.flush(name, gard: gard, agents: agents)
        |> Enum.reduce(acc, fn task, pending_state ->
          if pack_ok?(task, worker) do
            push_to_worker(channel_pid, {:push_tool_task, task_payload(task)})

            put_in(pending_state.pending[task.task_id], %{
              from_pid: task.from_pid,
              account_id: account_id,
              type: :tool,
              worker_key: key,
              task: Map.merge(%{account_id: account_id, attempts: 1}, task)
            })
          else
            reject_pack(task)
            pending_state
          end
        end)
      end)

    if :llm in capabilities do
      account_id
      |> TaskQueue.flush("__llm__", gard: gard, agents: agents)
      |> Enum.reduce(state, fn task, pending_state ->
        push_to_worker(channel_pid, {:llm_task, llm_task_payload(task)})

        put_in(pending_state.pending[task.task_id], %{
          from_pid: task.from_pid,
          account_id: account_id,
          type: :llm,
          worker_key: key
        })
      end)
    else
      state
    end
  end

  # Tool definitions the workers in `gard` (nil: no gard) serve for an account,
  # one per name. Only account-specific workers, not the default worker. A
  # sleeping worker's declared tools are as real as a connected one's — a
  # call to one wakes it — and serverless workers have no gard, so they
  # count on the no-gard side only. Dedup so a worker that is awake right
  # now does not list its tools twice.
  # Names with more than one definition among the workers serving `agent`,
  # in the tier that wins each name: the gard's own workers for a name they
  # serve, else the no-gard workers. A gard overriding a no-gard tool is by
  # design, not a conflict.
  defp conflicts(state, account_id, gard, agent) do
    [gard, nil]
    |> Enum.uniq()
    |> Enum.reduce({MapSet.new(), []}, fn g, {taken, found} ->
      by_name =
        state
        |> tool_defs_by_worker(account_id, g, agent)
        |> Enum.reject(&MapSet.member?(taken, tool_name(&1)))
        |> Enum.group_by(&tool_name/1, &Norns.Tools.WorkerTools.definition_hash(stringify(&1)))

      found = found ++ for({name, hashes} <- by_name, length(Enum.uniq(hashes)) > 1, do: name)
      {MapSet.union(taken, MapSet.new(Map.keys(by_name))), found}
    end)
    |> elem(1)
    |> Enum.sort()
  end

  defp stringify(%{} = tool), do: Map.new(tool, fn {k, v} -> {to_string(k), v} end)

  # Every serving worker's tools: a serverless worker that is connected
  # counts once, as it joined, not also as it was declared. A draining
  # worker is on its way out (a deploy replacing it), so its older
  # definitions don't count against its replacement's.
  defp tool_defs_by_worker(state, account_id, gard, agent) do
    connected =
      state.workers
      |> Enum.filter(fn {{tid, _}, w} ->
        tid == account_id and w.gard == gard and not w.draining and serves_agent?(w, agent)
      end)

    connected_keys = MapSet.new(connected, &elem(&1, 0))

    declared =
      if gard == nil do
        Enum.filter(state.serverless, fn {{tid, _} = key, %{worker: w}} ->
          tid == account_id and not MapSet.member?(connected_keys, key) and
            serves_agent?(ServerlessWorker.agents(w), agent)
        end)
      else
        []
      end

    Enum.flat_map(connected, fn {_, w} -> w.tools end) ++
      Enum.flat_map(declared, fn {_, %{worker: w}} -> w.tools end)
  end

  defp tool_defs_serving(state, account_id, gard, agent) do
    connected =
      state.workers
      |> Enum.filter(fn {{tid, _}, w} ->
        tid == account_id and w.gard == gard and serves_agent?(w, agent)
      end)
      |> Enum.flat_map(fn {_, worker} -> worker.tools end)

    declared =
      if gard == nil do
        state.serverless
        |> Enum.filter(fn {{tid, _}, %{worker: w}} ->
          tid == account_id and serves_agent?(ServerlessWorker.agents(w), agent)
        end)
        |> Enum.flat_map(fn {_, %{worker: w}} -> w.tools end)
      else
        []
      end

    Enum.uniq_by(connected ++ declared, &tool_name/1)
  end

  # Stop monitoring the previous incarnation registered under `key`, if any.
  # `:flush` drops a possibly-already-queued :DOWN for it so a later handler
  # can't act on a stale ref that no longer identifies the current worker.
  defp demonitor_existing(state, key) do
    case state.workers[key] do
      %{monitor_ref: ref} -> Process.demonitor(ref, [:flush])
      _ -> :ok
    end

    state
  end

  # A model answer whose process died with the call out: what it cost is
  # logged nowhere (a process that stops idle hands its calls on first, so
  # this is a death). Said, so the loss shows.
  defp warn_if_owner_gone(pid, task_id, %{type: :llm}, {:ok, resp}) when is_pid(pid) and node(pid) == node() do
    unless Process.alive?(pid) do
      Logger.warning(
        "LLM answer for task #{task_id} arrived after its subagent process died; " <>
          "its usage (#{inspect(resp["usage"])}) is not recorded"
      )
    end
  end

  defp warn_if_owner_gone(_pid, _task_id, _info, _result), do: :ok

  # A worker died holding tasks. Re-dispatch its tool calls; only give up on
  # one after `@max_tool_attempts` tries.
  #
  # The alternative — telling the subagent the tool failed — sounds safer and is
  # worse. Core cannot know whether the side effect happened, so the model
  # gets "worker disconnected" and retries, and that retry is a *new* call at
  # a new step with a new idempotency key, which no worker can recognise. The
  # effect then happens twice, reliably. Re-dispatching the same call with
  # the same key is what gives the worker something to recognise, and it is
  # the only version of this where "exactly once" means anything.
  #
  # The attempt cap is for the task that kills whatever runs it: after three
  # workers die holding it, the model is told, and it can decide.
  defp reclaim_worker_tasks(state, worker_key) do
    {lost, remaining} =
      Map.split_with(state.pending, fn {_task_id, info} ->
        Map.get(info, :worker_key) == worker_key
      end)

    state = %{state | pending: remaining}

    Enum.reduce(lost, state, fn {task_id, info}, acc ->
      case redispatchable(info) do
        {:ok, task} ->
          Logger.info(
            "Re-dispatching #{task.tool_name} (task #{task_id}, attempt #{task.attempts + 1}) " <>
              "after its worker disconnected"
          )

          place_tool_task(acc, %{task | attempts: task.attempts + 1})

        :no ->
          send(info.from_pid, {:task_result, task_id, {:error, "worker disconnected"}})
          acc
      end
    end)
  end

  defp redispatchable(%{type: :tool, task: %{attempts: attempts} = task})
       when attempts < @max_tool_attempts,
       do: {:ok, task}

  defp redispatchable(_info), do: :no

  # Both the unregister and DOWN paths can fire on the same disconnect;
  # Gards.mark_disconnected is idempotent, so calling it from both is safe.
  #
  # Isolated in an unlinked task: the registry holds every worker connection,
  # so a database hiccup must not crash it. The status write is best-effort
  # bookkeeping — a reconnecting worker re-claims the gard regardless.
  defp mark_gard_disconnected(%{gard: gard, account_id: account_id}) when not is_nil(gard) do
    Task.Supervisor.start_child(Norns.TaskSupervisor, fn ->
      try do
        Norns.Gards.mark_disconnected(account_id, gard)
      rescue
        e -> Logger.warning("failed to mark gard #{gard} disconnected: #{Exception.message(e)}")
      catch
        :exit, reason ->
          Logger.warning("failed to mark gard #{gard} disconnected: #{inspect(reason)}")
      end
    end)

    :ok
  end

  defp mark_gard_disconnected(_worker), do: :ok

  defp credential_names(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp credential_names(_), do: []

  defp tool_name(%{"name" => name}), do: name
  defp tool_name(name) when is_binary(name), do: name

  # A worker's tools grouped by the pack it put them in, packs by name and
  # tools in none (`pack: nil`) last: `[%{pack:, tools: [name]}]`.
  defp packs_of(tools) do
    tools
    |> Enum.group_by(&tool_pack/1, &tool_name/1)
    |> Enum.map(fn {pack, names} -> %{pack: pack, tools: Enum.sort(names)} end)
    |> Enum.sort_by(&{&1.pack == nil, &1.pack})
  end

  defp tool_pack(%{"pack" => pack}) when is_binary(pack) and pack != "", do: pack
  defp tool_pack(_), do: nil

  defp generate_task_id do
    :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
  end

  defp task_payload(task) do
    task
    |> Map.take([
      :task_id,
      :tool_name,
      :input,
      :subagent_id,
      :run_id,
      :caller,
      :idempotency_key,
      :credentials
    ])
    |> Map.put(:agent_id, Map.get(task, :agent))
    |> Map.put(:settings, Map.get(task, :settings) || %{})
  end

  defp llm_task_payload(task) do
    task
    |> Map.get(:input, %{})
    |> Map.put(:task_id, task.task_id)
  end

  defp caches_history?(worker), do: :message_cache in Map.get(worker, :features, [])

  # The delta was computed against what one connection holds; it replaces
  # the history only on that connection. Anyone else gets the list.
  defp with_delta(task, {pid, delta}, %{channel_pid: pid} = worker) do
    if caches_history?(worker),
      do: task |> Map.delete(:messages) |> Map.put(:messages_delta, delta),
      else: task
  end

  defp with_delta(task, _delta, _worker), do: task

  # A worker takes new tasks while its channel is alive and it has not
  # announced it is shutting down. In-flight tasks are unaffected either way.
  defp dispatchable?(worker), do: Process.alive?(worker.channel_pid) and not worker.draining

  # Whether a worker (or an agent scope) serves a run of `agent`. A task with
  # no agent comes from a caller that predates agents and matches any
  # worker; every subagent run names its agent. The `:default`-account pool
  # registers without a scope and serves every agent.
  defp serves_agent?(%{} = worker, agent),
    do: serves_agent?(Map.get(worker, :agents, :all), agent)

  # `:any` is the account-wide listing (`available_tools/2` without an
  # agent), never a dispatch: every worker's tools are in it.
  defp serves_agent?(_scope, :any), do: true
  defp serves_agent?({:shared, _ids}, nil), do: false
  defp serves_agent?({:shared, ids}, agent), do: agent in ids
  defp serves_agent?(_scope, nil), do: true
  defp serves_agent?(:all, _agent), do: true
  defp serves_agent?(ids, agent) when is_list(ids), do: agent in ids

  # Marks an LLM result served by one of the account's shared workers. A
  # call the worker made on the Agent's own key (`Norns.Agents.ModelKeys`,
  # `"model_key" => "agent"`) is the Agent's to pay, whoever served it.
  defp mark_shared(%{"model_key" => "agent"} = result, _worker),
    do: result |> Map.delete("shared_worker") |> Map.put("own_key", true)

  defp mark_shared(result, %{shared: shared}) when not is_nil(shared),
    do: Map.put(result, "shared_worker", true)

  defp mark_shared(result, _worker), do: result |> Map.delete("shared_worker") |> Map.delete("own_key")

  # How a scope reads outside the registry: a shared worker's current list.
  defp agents_out({:shared, ids}), do: ids
  defp agents_out(agents), do: agents

  # Pick a worker for one task, rotating through every worker that matches
  # so consecutive tasks for the same tool land on different workers. The
  # account's own workers are preferred; the `:default` pool is only
  # consulted when the account has none that match. Candidates are ordered by
  # key so the rotation is stable across calls, and the cursor advances
  # only on a hit so an idle period does not skew the next pick.
  #
  # A run whose last LLM step went to a worker that still holds its history
  # (`preferred`, the channel pid behind a pending delta) stays on that
  # worker when it still matches, so the delta applies instead of a full
  # resend. Such a pick leaves the cursor alone: it is affinity, not a turn.
  defp pick_worker(state, account_id, tool_name, preferred, matcher) do
    candidates =
      matching_workers(state, account_id, matcher)
      |> case do
        [] -> matching_workers(state, :default, matcher)
        own -> own
      end

    preferred = Enum.find(candidates, fn {_key, w} -> w.channel_pid == preferred end)

    cond do
      candidates == [] ->
        {nil, state}

      preferred ->
        {preferred, state}

      true ->
        cursor = Map.get(state.rotation, {account_id, tool_name}, 0)
        picked = Enum.at(candidates, rem(cursor, length(candidates)))
        {picked, put_in(state.rotation[{account_id, tool_name}], cursor + 1)}
    end
  end

  defp preferred_worker({pid, _delta}) when is_pid(pid), do: pid
  defp preferred_worker(_), do: nil

  defp matching_workers(state, account_id, matcher) do
    state.workers
    |> Enum.filter(fn {{tid, _}, worker} -> tid == account_id and matcher.(worker) end)
    |> Enum.sort_by(fn {key, _} -> key end)
  end

  defp push_to_worker(channel_pid, message) do
    send(channel_pid, message)
  end
end
