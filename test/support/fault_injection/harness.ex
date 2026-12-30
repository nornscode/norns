defmodule Norns.FaultInjection do
  @moduledoc """
  Fault-injection harness: a disposable account, disposable workers on the
  public worker protocol, the public REST API, and the faults themselves.

  The faults are deliberately blunt:

    * `kill_subagent/2` — one subagent process dies (`:kill`, no terminate)
      while the rest of the node stays up.
    * `kill_worker/2` — a worker's connection drops with no drain.
    * `restart_core/1` — what a node restart does to in-memory state: every
      subagent process and worker connection goes, and the worker registry
      and task queue restart empty. `resume/1` then runs the boot-time
      recovery (`Norns.Workers.ResumeSubagents.resume_orphans/0`) and
      reports how long it took. A real BEAM restart is the rehearsal's job
      (`docs/fault-injection.md`); this is the part a test can repeat.

  Every scenario runs with the shared `:default` test worker detached, so
  no task can quietly fall back to it, and everything is restored on exit.
  """

  import ExUnit.Assertions

  import Ecto.Query

  alias Norns.FaultInjection.{ChannelWorker, Ledger, Script}
  alias Norns.Repo
  alias Norns.Runs
  alias Norns.Runs.Run
  alias Norns.Workers.WorkerRegistry

  @terminal ~w(completed failed cancelled superseded)

  def terminal_statuses, do: @terminal

  @doc "Set up one scenario. Call from `setup`; returns the context map."
  def setup_env(attrs \\ %{}) do
    account = Norns.DataCase.create_account()
    subagent = Norns.DataCase.create_subagent(account, attrs)
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "fault-injection")

    ledger = Ledger.start()
    script = Script.start()
    {:ok, tracker} = Agent.start(fn -> [] end)

    detach_default_worker()

    ExUnit.Callbacks.on_exit(fn ->
      for pid <- Agent.get(tracker, & &1), Process.alive?(pid), do: ChannelWorker.kill(pid)
      Agent.stop(tracker)
      Script.stop(script)
      Ledger.stop(ledger)
      restore_default_worker()
    end)

    %{
      account: account,
      subagent: subagent,
      token: key.token,
      ledger: ledger,
      script: script,
      tracker: tracker,
      seed: ExUnit.configuration()[:seed]
    }
  end

  # -- workers --

  def start_worker(fi, opts \\ []) do
    opts =
      Keyword.merge(
        [token: fi.token, ledger: fi.ledger, script: fi.script, observer: self()],
        opts
      )

    {:ok, pid} = ChannelWorker.start(opts)
    Agent.update(fi.tracker, &[pid | &1])
    worker_id = Keyword.get(opts, :worker_id, "fi-worker")

    wait_until(fn ->
      Enum.any?(WorkerRegistry.connected_workers(fi.account.id), &(&1.worker_id == worker_id))
    end)

    pid
  end

  def kill_worker(fi, pid) do
    ChannelWorker.kill(pid)
    # The channel notices its transport went and unregisters; the registry
    # reclaims what it held. Wait for that, so the next step sees it done.
    wait_until(fn -> not Enum.any?(WorkerRegistry.connected_workers(fi.account.id)) end)
    sync_registry()
  end

  def sync_registry do
    :sys.get_state(WorkerRegistry)
    :sys.get_state(Norns.Workers.TaskQueue)
    :ok
  end

  # -- faults on core --

  def subagent_pid(fi, conversation_key) do
    case Norns.Subagents.Registry.lookup(fi.account.id, fi.subagent.id, conversation_key) do
      {:ok, pid} -> pid
      :error -> nil
    end
  end

  def kill_subagent(fi, conversation_key) do
    pid =
      subagent_pid(fi, conversation_key) || flunk("no subagent process for #{conversation_key}")

    brutal_kill(pid)
  end

  # Suspend first so the process dies between callbacks rather than inside a
  # query, which would take the test's sandbox connection down with it.
  defp brutal_kill(pid) do
    ref = Process.monitor(pid)

    try do
      :sys.suspend(pid)
    catch
      :exit, _ -> :ok
    end

    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      2_000 -> flunk("process #{inspect(pid)} did not die")
    end
  end

  def restart_core(fi) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Norns.SubagentSupervisor),
        is_pid(pid),
        do: brutal_kill(pid)

    for pid <- Agent.get(fi.tracker, & &1), Process.alive?(pid), do: ChannelWorker.kill(pid)

    # A manual terminate/restart does not count against the application
    # supervisor's restart intensity, so repeated scenarios cannot take
    # the application down.
    for child <- [Norns.Workers.WorkerRegistry, Norns.Workers.TaskQueue] do
      :ok = Supervisor.terminate_child(Norns.Supervisor, child)
      {:ok, _} = Supervisor.restart_child(Norns.Supervisor, child)
    end

    Norns.Workers.ServerlessWorkers.load_all()
    :ok
  end

  @doc "Boot-time recovery. Returns the milliseconds it took to start the resumed processes."
  def resume(_fi) do
    started = System.monotonic_time(:millisecond)
    Norns.Workers.ResumeSubagents.resume_orphans()
    System.monotonic_time(:millisecond) - started
  end

  # -- the public API --

  def api(fi, method, path, params \\ %{}) do
    conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer #{fi.token}")
      |> Plug.Conn.put_req_header("content-type", "application/json")

    conn = Phoenix.ConnTest.dispatch(conn, NornsWeb.Endpoint, method, path, params)
    body = if conn.resp_body in [nil, ""], do: nil, else: Jason.decode!(conn.resp_body)
    {conn.status, body}
  end

  def send_message(fi, content, conversation_key, extra \\ %{}) do
    {status, body} =
      api(
        fi,
        :post,
        "/api/v2/subagents/#{fi.subagent.id}/messages",
        Map.merge(%{"content" => content, "conversation_key" => conversation_key}, extra)
      )

    assert status == 202, "send_message: #{status} #{inspect(body)}"
    body["run_id"]
  end

  def reply(fi, run_id, answer, extra \\ %{}) do
    api(fi, :post, "/api/v2/runs/#{run_id}/reply", Map.merge(%{"answer" => answer}, extra))
  end

  # -- observation --

  def run(run_id), do: Runs.get_run!(run_id)

  def events(run_id), do: Runs.list_events(run_id)

  def count_events(run_id, type), do: run_id |> events() |> Enum.count(&(&1.event_type == type))

  def event_types(run_id), do: run_id |> events() |> Enum.map(& &1.event_type)

  def runs_in_conversation(fi, conversation_key) do
    case Norns.Conversations.get_conversation_by_subagent_key(fi.subagent.id, conversation_key) do
      nil ->
        []

      conversation ->
        Repo.all(from(r in Run, where: r.conversation_id == ^conversation.id, order_by: r.id))
    end
  end

  def wait_status(run_id, statuses, timeout \\ 3_000) do
    statuses = List.wrap(statuses)

    wait_until(
      fn ->
        run = run(run_id)
        if run.status in statuses, do: run
      end,
      timeout,
      fn ->
        "run #{run_id} never reached #{inspect(statuses)}; it is #{run(run_id).status}: #{inspect(event_types(run_id))}"
      end
    )
  end

  # -- wall-clock alignment, for behaviour that depends on where in a
  # second something happens (a wait resumed after a restart) --

  @doc "Sleep until the wall clock is `target_ms` into a second."
  def sleep_to_ms_of_second(target_ms) do
    now = rem(System.os_time(:millisecond), 1_000)
    Process.sleep(rem(target_ms - now + 1_000, 1_000))
  end

  @doc "Sleep until the wall-clock time `at`."
  def sleep_until(%DateTime{} = at) do
    Process.sleep(max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0))
  end

  @doc "The first event of `type` in a run's log, or nil."
  def first_event(run_id, type), do: run_id |> events() |> Enum.find(&(&1.event_type == type))

  def wait_until(fun, timeout \\ 3_000, message \\ fn -> "condition never held" end) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline, message)
  end

  defp do_wait(fun, deadline, message) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk(message.())
        else
          Process.sleep(20)
          do_wait(fun, deadline, message)
        end

      value ->
        value
    end
  end

  @doc "Like `wait_until/3`, but returns false at the deadline instead of failing."
  def eventually?(fun, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn -> fun.() end)
    |> Enum.reduce_while(false, fn result, _ ->
      cond do
        result -> {:halt, true}
        System.monotonic_time(:millisecond) > deadline -> {:halt, false}
        true -> Process.sleep(20) && {:cont, false}
      end
    end)
  end

  # -- the shared default worker --

  defp detach_default_worker do
    WorkerRegistry.unregister_worker(:default, "test-worker")
    sync_registry()
  end

  defp restore_default_worker do
    case Process.whereis(Norns.TestWorker) do
      nil ->
        :ok

      pid ->
        tools = :sys.get_state(pid).tools |> Enum.map(&Norns.TestWorker.Tool.to_def/1)

        WorkerRegistry.register_worker(:default, "test-worker", pid, tools,
          capabilities: [:llm, :tools]
        )
    end
  end
end
