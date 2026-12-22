defmodule Norns.Workers.TaskQueue do
  @moduledoc """
  Holds pending tool tasks when no worker is available.
  Tasks are flushed when a worker reconnects with matching tools.
  """

  use GenServer

  @stale_timeout_ms 300_000
  @sweep_interval_ms 30_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Add a task to the queue."
  def enqueue(account_id, task) do
    GenServer.cast(__MODULE__, {:enqueue, account_id, task})
  end

  @doc """
  Flush and return all queued tasks for a tool name.

  Pass `gard:` to match strictly on the task's gard (nil matches only
  no-gard tasks) — a queued gard-bound task must never flush to a worker in
  a different gard. Tool and LLM tasks both carry the run's gard: tools for
  filesystem affinity, LLM so a gard deployment's credentials never serve
  other runs. Without the option, gard is ignored.

  Pass `agents:` (the worker's agent scope, `:all` or ids) to flush only
  tasks of runs in those agents. A task with no agent matches any scope.
  """
  def flush(account_id, tool_name, opts \\ []) do
    GenServer.call(__MODULE__, {:flush, account_id, tool_name, opts})
  end

  @doc "Everything queued for an account, left in place."
  def peek(account_id) do
    GenServer.call(__MODULE__, {:peek, account_id})
  end

  @doc """
  Forget every task `from_pid` is waiting on. A subagent process that cancels
  its run calls this, so a tool call queued for a worker that is not here
  yet is not carried out when the worker arrives. Returns how many went.
  """
  def drop(account_id, from_pid), do: account_id |> take(from_pid) |> length()

  @doc """
  Remove and return every task `from_pid` is waiting on. What comes back was
  never handed to a worker, and now never will be.
  """
  def take(account_id, from_pid) do
    GenServer.call(__MODULE__, {:take, account_id, from_pid})
  end

  # -- Callbacks --

  @impl true
  def init(_opts) do
    schedule_sweep()
    {:ok, %{queues: %{}}}
  end

  @impl true
  def handle_cast({:enqueue, account_id, task}, state) do
    task = Map.put_new(task, :queued_at, System.monotonic_time(:millisecond))
    queue = Map.get(state.queues, account_id, [])
    state = put_in(state.queues[account_id], queue ++ [task])
    {:noreply, state}
  end

  @impl true
  def handle_call({:peek, account_id}, _from, state) do
    {:reply, Map.get(state.queues, account_id, []), state}
  end

  def handle_call({:flush, account_id, tool_name, opts}, _from, state) do
    queue = Map.get(state.queues, account_id, [])

    agents = Keyword.get(opts, :agents, :all)

    gard_ok =
      case Keyword.fetch(opts, :gard) do
        {:ok, gard} -> fn task -> Map.get(task, :gard) == gard end
        :error -> fn _task -> true end
      end

    matcher = fn task ->
      task.tool_name == tool_name and gard_ok.(task) and agent_ok?(agents, Map.get(task, :agent))
    end

    {matching, remaining} = Enum.split_with(queue, matcher)
    state = put_in(state.queues[account_id], remaining)

    # A task whose owner is gone (the run crashed, or was cancelled with no
    # process to purge the queue) has nobody to answer to; a worker would
    # only carry out its side effect for a result that is thrown away.
    {:reply, Enum.filter(matching, &owner_alive?/1), state}
  end

  def handle_call({:take, account_id, from_pid}, _from, state) do
    queue = Map.get(state.queues, account_id, [])
    {taken, remaining} = Enum.split_with(queue, &(Map.get(&1, :from_pid) == from_pid))
    state = put_in(state.queues[account_id], remaining)
    {:reply, taken, state}
  end

  # A shared worker takes only runs of the Agents it names, never a task
  # with no agent.
  defp agent_ok?({:shared, _ids}, nil), do: false
  defp agent_ok?({:shared, ids}, agent), do: agent in ids
  defp agent_ok?(_agents, nil), do: true
  defp agent_ok?(:all, _agent), do: true
  defp agent_ok?(ids, agent), do: agent in ids

  defp owner_alive?(%{from_pid: pid}) when is_pid(pid), do: Process.alive?(pid)
  defp owner_alive?(_task), do: true

  @impl true
  def handle_info(:sweep_stale, state) do
    now = System.monotonic_time(:millisecond)

    queues =
      Map.new(state.queues, fn {account_id, tasks} ->
        {stale, fresh} =
          Enum.split_with(tasks, fn task ->
            now - task.queued_at > @stale_timeout_ms
          end)

        # Notify waiting processes that their tasks timed out. `:task_result`
        # is the name the subagent process has clauses for; `:tool_result` is
        # the legacy one, which no longer reaches anything that listens —
        # it crashed the subagent on a function_clause instead of timing the
        # run out, and left the conversation locked (issue #3).
        Enum.each(stale, fn task ->
          if pid = task[:from_pid], do: send(pid, {:task_result, task.task_id, {:error, :timeout}})
        end)

        {account_id, fresh}
      end)

    schedule_sweep()
    {:noreply, %{state | queues: queues}}
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep_stale, @sweep_interval_ms)
  end
end
