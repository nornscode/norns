defmodule Norns.Subagents.Recovery do
  @moduledoc """
  Brings a conversation's active run back when the process holding it dies
  while the node stays up (guarantee 3, `docs/run-recovery.md`).

  Subagent processes are `restart: :temporary`: a supervisor restart would
  reuse the first child spec, and a run that crashes on every resume would
  trip the supervisor's restart intensity and take every other subagent
  process down with it. Instead, `Norns.Subagents.Registry` hands each
  process it starts to `watch/2`, and this server monitors it.

  When a watched process exits with any reason but `:normal` or a shutdown
  (`stop_subagent`, archive, a test's teardown), the conversation gets an
  attempt after the next delay in `backoff_ms`. An attempt, in a task:

    * does nothing if a process is registered for the conversation again,
      or its active run is held by one (a send got there first and took it
      up: `Process` adopts the active run when it starts);
    * does nothing if the conversation has no active run;
    * refuses to choose when it has more than one, and logs them
      (`Norns.Runs.ActiveRuns`);
    * leaves the run alone while its subagent is archived or its Agent is
      paused (pause and archive cancel their runs; a run left over is for
      the operator, not for recovery);
    * otherwise resumes the run from its log (`Registry.resume_subagent/4`).

  A conversation that has died `length(backoff_ms)` times within
  `window_ms` gets no further attempt: its active run is failed with the
  policy code `recovery_exhausted` (`Runs.Cancel.fail_orphan/2`), so a run
  that kills its process on every resume ends instead of looping.

  With `sweep_ms` set, `ResumeSubagents.resume_orphans/0` also runs on that
  interval: a death this server missed (it restarted, or a process was not
  started through the registry) is found by its active row.
  """

  use GenServer

  require Logger

  alias Norns.{Conversations, Runs}
  alias Norns.Subagents.Registry

  @defaults [backoff_ms: [0, 1_000, 5_000, 30_000, 120_000], window_ms: 15 * 60_000, sweep_ms: 60_000]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Watch `pid`, registered under `key` (`{account_id, subagent_id, conversation_key}`)."
  def watch(pid, key) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:watch, pid, key}), else: :ok
  end

  @doc "Forget every death and pending attempt. For tests, between tests."
  def reset do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :reset), else: :ok
  end

  @doc false
  def config(key), do: Keyword.get(Application.get_env(:norns, __MODULE__, []), key, @defaults[key])

  # -- Server --

  @impl true
  def init(_opts) do
    state = %{monitors: %{}, deaths: %{}, generation: 0}
    schedule_sweep()

    # Restarted while processes run: watch them again.
    monitors =
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Norns.SubagentSupervisor),
          is_pid(pid),
          {_, _, _} = key <- Elixir.Registry.keys(Norns.SubagentRegistry, pid),
          into: %{},
          do: {Process.monitor(pid), key}

    {:ok, %{state | monitors: monitors}}
  end

  @impl true
  def handle_call({:watch, pid, key}, _from, state) do
    {:reply, :ok, put_in(state.monitors[Process.monitor(pid)], key)}
  end

  def handle_call(:reset, _from, state) do
    for ref <- Map.keys(state.monitors), do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | monitors: %{}, deaths: %{}, generation: state.generation + 1}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {key, monitors} ->
        state = %{state | monitors: monitors}
        if deliberate?(reason), do: {:noreply, state}, else: {:noreply, died(state, key, reason)}
    end
  end

  def handle_info({:attempt, key, generation}, %{generation: generation} = state) do
    start_task(fn -> attempt(key) end)
    {:noreply, state}
  end

  def handle_info({:exhausted, key, generation}, %{generation: generation} = state) do
    start_task(fn -> give_up(key) end)
    {:noreply, %{state | deaths: Map.delete(state.deaths, key)}}
  end

  def handle_info({tag, _key, _stale}, state) when tag in [:attempt, :exhausted], do: {:noreply, state}

  def handle_info(:sweep, state) do
    start_task(&Norns.Workers.ResumeSubagents.resume_orphans/0)
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp deliberate?(:normal), do: true
  defp deliberate?(:shutdown), do: true
  defp deliberate?({:shutdown, _}), do: true
  defp deliberate?(_), do: false

  defp died(state, key, reason) do
    now = System.monotonic_time(:millisecond)
    window = config(:window_ms)
    backoff = config(:backoff_ms)
    deaths = [now | Enum.filter(Map.get(state.deaths, key, []), &(now - &1 < window))]
    n = length(deaths)

    Logger.warning("Subagent process #{inspect(key)} died (#{inspect(reason)}); death #{n} of #{length(backoff)} allowed")

    if n > length(backoff) do
      send(self(), {:exhausted, key, state.generation})
    else
      Process.send_after(self(), {:attempt, key, state.generation}, Enum.at(backoff, n - 1))
    end

    put_in(state.deaths[key], deaths)
  end

  defp schedule_sweep do
    case config(:sweep_ms) do
      ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), :sweep, ms)
      _ -> :ok
    end
  end

  # Under the task supervisor, so nothing here blocks the watch calls, and
  # a test's teardown waits for it.
  defp start_task(fun) do
    Task.Supervisor.start_child(Norns.TaskSupervisor, fn ->
      try do
        fun.()
      rescue
        e -> Logger.error("Recovery attempt failed: #{Exception.message(e)}")
      end
    end)
  end

  # -- Attempts --

  @doc false
  def attempt({account_id, subagent_id, conversation_key} = key) do
    with {:ok, run} <- recoverable(key) do
      case Registry.resume_subagent(run.id, subagent_id, account_id, conversation_key: conversation_key) do
        {:ok, _pid} -> Logger.info("Recovered run #{run.id} after its process died")
        {:error, {:already_started, _pid}} -> :ok
        {:error, reason} -> Logger.error("Could not recover run #{run.id}: #{inspect(reason)}")
      end
    end
  end

  defp give_up(key) do
    with {:ok, run} <- recoverable(key) do
      Logger.error("Run #{run.id}: its process kept dying; failing it")
      error = Norns.Runtime.Errors.classify({:policy, :recovery_exhausted, "The run's process kept stopping during recovery"})
      Norns.Runs.Cancel.fail_orphan(run, error)
    end
  end

  # The conversation's one active run, if nothing holds it and nothing
  # should stop it coming back.
  defp recoverable({account_id, subagent_id, conversation_key}) do
    with :error <- Registry.lookup(account_id, subagent_id, conversation_key),
         %{id: conversation_id} <- Conversations.get_conversation_by_subagent_key(subagent_id, conversation_key),
         [run_id] <- one_run(Runs.active_run_ids(conversation_id), conversation_id),
         run = Runs.get_run!(run_id),
         :ok <- allowed(run) do
      {:ok, run}
    else
      _ -> :skip
    end
  end

  defp one_run([_, _ | _] = ids, conversation_id) do
    Logger.error("Conversation #{conversation_id} has #{length(ids)} active runs (#{Enum.join(ids, ", ")}); not recovering any; see Norns.Release.audit_active_runs/0")
    :many
  end

  defp one_run(ids, _conversation_id), do: ids

  @doc """
  Whether a process may take up `run` from its log: the one gate every
  resume and adoption passes (`Registry.resume_subagent/4`, a process
  taking up its conversation's run, a parent bringing back its child).

    * A run whose log has already ended may always be taken up: the
      process only settles it and runs nothing.
    * `{:error, :archived}` or `{:error, :paused}` while its subagent is
      archived or its Agent paused.
    * `{:error, :duplicate_active_runs}` while its conversation has more
      than one active run: nothing chooses between them
      (`Norns.Runs.ActiveRuns`).
  """
  def gate(run_id) when is_integer(run_id) do
    case Runs.get_run(run_id) do
      nil -> {:error, :not_found}
      run -> gate(run)
    end
  end

  def gate(%Norns.Runs.Run{} = run) do
    cond do
      Runs.terminal_event(run.id) -> :ok
      (reason = allowed(run)) != :ok -> {:error, reason}
      length(Runs.active_run_ids(run.conversation_id)) > 1 -> {:error, :duplicate_active_runs}
      true -> :ok
    end
  end

  @doc false
  def allowed(run) do
    cond do
      Norns.Subagents.get_subagent!(run.subagent_id).archived_at -> :archived
      Norns.Agents.Control.paused_agent_of(run.subagent_id) -> :paused
      true -> :ok
    end
  end
end
