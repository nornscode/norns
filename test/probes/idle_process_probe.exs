# Idle-process probe for reliability guarantee 7 (docs/reliability.md).
#
# Measures subagent process count and memory after many short conversations
# and a quiet period, and checks that conversations parked on ask_human are
# still answerable afterwards. Bounded: every knob is clamped, every wait has
# a deadline, and the probe stops every process it started.
#
# It commits real rows, so it runs only against its own disposable database
# (a MIX_TEST_PARTITION of the test database), with a real connection pool in
# place of the test sandbox. In the test container:
#
#     export MIX_ENV=test MIX_TEST_PARTITION=_probe
#     mix ecto.create && mix ecto.migrate
#     PROBE_CONVERSATIONS=10000 PROBE_QUIET_MS=10000 mix run --no-start test/probes/idle_process_probe.exs
#
# Knobs: PROBE_CONVERSATIONS (1..10_000, default 1000), PROBE_PARKED (0..50,
# default 5), PROBE_QUIET_MS (0..120_000, default 2000), PROBE_CONCURRENCY
# (1..50, default 8), PROBE_REVISION (recorded only), PROBE_OUT (also write
# the JSON result to this file). Exits 0 when every conversation finished and
# every parked one was answered, 1 otherwise.

partition = System.get_env("MIX_TEST_PARTITION", "")

if Mix.env() != :test or partition == "" do
  IO.puts(:stderr, "refusing: run with MIX_ENV=test and MIX_TEST_PARTITION set to a disposable database")
  System.halt(2)
end

# The test config pools through the sandbox; a long-lived process there holds
# a connection for life, which would measure the sandbox, not the runtime.
repo = Application.fetch_env!(:norns, Norns.Repo)
Application.put_env(:norns, Norns.Repo, Keyword.merge(repo, pool: DBConnection.ConnectionPool, pool_size: 20))
Logger.configure(level: :warning)
{:ok, _} = Application.ensure_all_started(:norns)
{:ok, _} = Norns.TestWorker.start_link()

defmodule IdleProbe do
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM

  def knob(name, default, min, max) do
    case Integer.parse(System.get_env(name, "")) do
      {n, ""} -> n |> max(min) |> min(max)
      _ -> default
    end
  end

  def children, do: for({_, pid, _, _} <- DynamicSupervisor.which_children(Norns.SubagentSupervisor), is_pid(pid), do: pid)

  def snapshot(pids, label) do
    bytes = Enum.map(pids, fn pid -> with {:memory, n} <- Process.info(pid, :memory), do: n, else: (_ -> 0) end)
    total = Enum.sum(bytes)

    %{
      label: label,
      supervised: DynamicSupervisor.count_children(Norns.SubagentSupervisor).active,
      registered: Elixir.Registry.count(Norns.SubagentRegistry),
      probe_pids_alive: Enum.count(pids, &Process.alive?/1),
      probe_pids_bytes: total,
      probe_pid_mean_bytes: if(pids == [], do: 0, else: div(total, length(pids))),
      probe_pid_max_bytes: Enum.max(bytes, fn -> 0 end),
      beam_total_bytes: :erlang.memory(:total),
      beam_processes_bytes: :erlang.memory(:processes),
      beam_process_count: :erlang.system_info(:process_count)
    }
  end

  def collect(_event, 0, _deadline), do: :ok

  def collect(event, n, deadline) do
    receive do
      {^event, _} -> collect(event, n - 1, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:missing, n}
    end
  end

  # `:ok` on older cores, `{:ok, tool_call_id}` once replies name their question.
  def delivered?(:ok), do: true
  def delivered?({:ok, _}), do: true
  def delivered?(_), do: false

  def ask(i) do
    %{
      content: [%{"type" => "tool_use", "id" => "ask_#{i}", "name" => "ask_human", "input" => %{"question" => "ok #{i}?"}}],
      stop_reason: "tool_use"
    }
  end

  def run do
    n = knob("PROBE_CONVERSATIONS", 1000, 1, 10_000)
    parked_n = knob("PROBE_PARKED", 5, 0, 50)
    quiet = knob("PROBE_QUIET_MS", 2000, 0, 120_000)
    conc = knob("PROBE_CONCURRENCY", 8, 1, 50)

    {:ok, account} = Norns.Accounts.create_account(%{name: "Idle probe", slug: "idle-probe-#{System.unique_integer([:positive])}"})

    {:ok, subagent} =
      Norns.Subagents.create_subagent(%{account_id: account.id, name: "idle-probe", system_prompt: "probe", status: "idle"})

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    before = MapSet.new(children())
    baseline = snapshot([], "baseline")

    # Parked work first, while the LLM script is ours alone.
    parked =
      for i <- 1..parked_n//1 do
        LLM.set_responses([ask(i)])
        {:ok, run_id} = Registry.send_message(account.id, subagent.id, "park #{i}", conversation_key: "parked_#{i}")
        :ok = collect(:waiting_for_user, 1, System.monotonic_time(:millisecond) + 5000)
        run_id
      end

    # Keyless sends, as an API client that names no conversation makes them;
    # the test worker answers each with its default end_turn reply.
    LLM.set_responses([])
    started = System.monotonic_time(:millisecond)

    completion =
      1..n
      |> Enum.chunk_every(conc)
      |> Enum.reduce_while(:ok, fn batch, :ok ->
        batch
        |> Task.async_stream(fn i -> {:ok, _} = Registry.send_message(account.id, subagent.id, "short #{i}") end,
          max_concurrency: conc,
          timeout: 30_000
        )
        |> Stream.run()

        case collect(:completed, length(batch), System.monotonic_time(:millisecond) + 30_000) do
          :ok -> {:cont, :ok}
          missing -> {:halt, missing}
        end
      end)

    work_ms = System.monotonic_time(:millisecond) - started
    pids = Enum.reject(children(), &MapSet.member?(before, &1))
    after_work = snapshot(pids, "after_work")
    Process.sleep(quiet)
    after_quiet = snapshot(pids, "after_quiet")
    Enum.each(pids, &:erlang.garbage_collect/1)
    after_gc = snapshot(pids, "after_quiet_gc")

    statuses = subagent.id |> Norns.Runs.list_runs() |> Enum.frequencies_by(& &1.status)

    answered =
      Enum.count(parked, fn run_id ->
        LLM.set_responses([%{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}])

        delivered?(Registry.reply_to_human(account.id, Norns.Runs.get_run!(run_id), "yes")) and
          collect(:completed, 1, System.monotonic_time(:millisecond) + 5000) == :ok
      end)

    Enum.each(children(), &DynamicSupervisor.terminate_child(Norns.SubagentSupervisor, &1))

    result = %{
      revision: System.get_env("PROBE_REVISION"),
      database_partition: System.get_env("MIX_TEST_PARTITION"),
      knobs: %{conversations: n, parked: parked_n, quiet_ms: quiet, concurrency: conc},
      completion: inspect(completion),
      work_ms: work_ms,
      snapshots: [baseline, after_work, after_quiet, after_gc],
      run_statuses: statuses,
      parked_answered_after_quiet: answered
    }

    json = Jason.encode!(result, pretty: true)
    IO.puts("IDLE_PROBE_RESULT " <> json)
    if out = System.get_env("PROBE_OUT"), do: File.write!(out, json)

    if completion == :ok and answered == parked_n, do: 0, else: 1
  end
end

System.halt(IdleProbe.run())
