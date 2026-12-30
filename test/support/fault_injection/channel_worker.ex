defmodule Norns.FaultInjection.ChannelWorker do
  @moduledoc """
  A disposable worker that speaks the public worker protocol.

  It authenticates on `NornsWeb.WorkerSocket` with an API key, joins
  `worker:lobby` like any external worker, receives `llm_task` and
  `tool_task` pushes, and answers with `tool_result`. Nothing in it calls
  the registry directly. Killing it takes its channel process down with no
  terminate callback, so the registry learns of it from its monitor (the
  `:DOWN` path), as it does for a crashed connection.

  Every task payload is round-tripped through JSON first, so the worker sees
  what a remote worker would see on the wire (string keys, no atoms).

  Options:

    * `:token` (required) — API key token for the socket
    * `:ledger` (required) — `Norns.FaultInjection.Ledger` to record into
    * `:script` (required) — `Norns.FaultInjection.Script` for llm tasks
    * `:worker_id` — default `"fi-worker"`; a reconnect reuses it
    * `:tools` — tool names this worker serves (default `["send_email"]`)
    * `:capabilities` — default `["llm", "tools"]`
    * `:tool_plan` — `%{tool_name => :ack | :effect_then_hold | :hold}`
      (default `:ack`). `:effect_then_hold` performs the effect and never
      acknowledges it: the shape of a worker that dies after acting.
    * `:dedupe` — when true the worker treats the ledger as its durable
      memory and answers a task whose idempotency key it has already acted
      on with `duplicate: true`, without a second effect
    * `:observer` — pid sent `{:fi, event, worker_pid, task}` for
      `:llm_held`, `:tool_held`, `:effect_done`
  """

  use GenServer

  import Phoenix.ChannelTest, only: [subscribe_and_join: 4, push: 3]

  alias Norns.FaultInjection.{Ledger, Script}

  @endpoint NornsWeb.Endpoint

  def start(opts) do
    # Not linked: the test kills it, and must not die with it.
    GenServer.start(__MODULE__, opts)
  end

  @doc "Kill the worker the way a crashed process or a dropped socket would: no drain, no goodbye."
  def kill(pid) do
    ref = Process.monitor(pid)
    # The channel supervisor first: killed, it takes the channel with it
    # silently, and the channel's link takes the worker.
    sup = :sys.get_state(pid).sup
    Process.exit(sup, :kill)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      2_000 -> raise "worker did not die"
    end
  end

  @doc "Answer a task the worker is holding."
  def ack(pid, task_id, result \\ "held result"), do: GenServer.call(pid, {:ack, task_id, result})

  @doc "Answer a held llm task with `response` (a Script step)."
  def answer_llm(pid, task_id, response),
    do: GenServer.call(pid, {:answer_llm, task_id, response})

  @impl true
  def init(opts) do
    token = Keyword.fetch!(opts, :token)
    worker_id = Keyword.get(opts, :worker_id, "fi-worker")
    tools = Keyword.get(opts, :tools, ["send_email"])

    {:ok, sup, socket} = connect_socket(token)

    {:ok, _reply, socket} =
      subscribe_and_join(socket, NornsWeb.WorkerChannel, "worker:lobby", %{
        "worker_id" => worker_id,
        "tools" =>
          Enum.map(
            tools,
            &%{"name" => &1, "description" => "fault-injection #{&1}", "input_schema" => %{}}
          ),
        "capabilities" => Keyword.get(opts, :capabilities, ["llm", "tools"])
      })

    {:ok,
     %{
       socket: socket,
       sup: sup,
       worker_id: worker_id,
       ledger: Keyword.fetch!(opts, :ledger),
       script: Keyword.fetch!(opts, :script),
       tool_plan: Keyword.get(opts, :tool_plan, %{}),
       dedupe: Keyword.get(opts, :dedupe, false),
       observer: Keyword.get(opts, :observer)
     }}
  end

  @impl true
  def handle_call({:ack, task_id, result}, _from, state) do
    reply(state, %{"task_id" => task_id, "status" => "ok", "result" => result})
    {:reply, :ok, state}
  end

  def handle_call({:answer_llm, task_id, response}, _from, state) do
    reply(state, Map.put(response, "task_id", task_id))
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(%Phoenix.Socket.Message{event: "llm_task", payload: payload}, state) do
    task = wire(payload)

    Ledger.record(state.ledger, :llm_request, %{
      worker_id: state.worker_id,
      run_id: task["run_id"],
      step: task["step"],
      task_id: task["task_id"]
    })

    case Script.next(state.script, task) do
      :hold -> notify(state, :llm_held, task)
      response -> reply(state, Map.put(response, "task_id", task["task_id"]))
    end

    {:noreply, state}
  end

  def handle_info(%Phoenix.Socket.Message{event: "tool_task", payload: payload}, state) do
    task = wire(payload)
    key = task["idempotency_key"]
    name = task["tool_name"]

    Ledger.record(state.ledger, :delivery, %{
      worker_id: state.worker_id,
      tool: name,
      task_id: task["task_id"],
      run_id: task["run_id"],
      subagent_id: task["subagent_id"],
      idempotency_key: key
    })

    remembered = if state.dedupe, do: Ledger.effect_for_key(state.ledger, key)

    cond do
      remembered ->
        Ledger.record(state.ledger, :duplicate, %{
          worker_id: state.worker_id,
          tool: name,
          idempotency_key: key,
          run_id: task["run_id"]
        })

        reply(state, %{
          "task_id" => task["task_id"],
          "status" => "ok",
          "result" => remembered.result,
          "duplicate" => true
        })

      Map.get(state.tool_plan, name, :ack) == :hold ->
        notify(state, :tool_held, task)

      true ->
        result = "effect #{System.unique_integer([:positive])} for #{name}"

        Ledger.record(state.ledger, :effect, %{
          worker_id: state.worker_id,
          tool: name,
          task_id: task["task_id"],
          run_id: task["run_id"],
          idempotency_key: key,
          input: task["input"],
          result: result
        })

        case Map.get(state.tool_plan, name, :ack) do
          :effect_then_hold -> notify(state, :effect_done, task)
          _ -> reply(state, %{"task_id" => task["task_id"], "status" => "ok", "result" => result})
        end
    end

    {:noreply, state}
  end

  # Replies to our own pushes, and anything else the channel sends.
  def handle_info(_msg, state), do: {:noreply, state}

  defp reply(state, payload), do: push(state.socket, "tool_result", payload)

  # `Phoenix.ChannelTest.connect/2` only works from the test process. This
  # is the same connect, with a channel supervisor the worker owns, so the
  # worker's death takes its channel with it the way a dropped socket does.
  defp connect_socket(token) do
    {:ok, sup} =
      Supervisor.start_link([], strategy: :one_for_one, max_restarts: 1_000_000, max_seconds: 1)

    {:ok, state} =
      NornsWeb.WorkerSocket.connect(%{
        endpoint: @endpoint,
        transport: {Phoenix.ChannelTest, sup},
        options: [serializer: [{Phoenix.ChannelTest.NoopSerializer, "~> 1.0.0"}]],
        params: %{"token" => token},
        connect_info: %{}
      })

    {:ok, {_, socket}} = NornsWeb.WorkerSocket.init(state)
    {:ok, sup, socket}
  end

  defp notify(%{observer: nil}, _event, _task), do: :ok
  defp notify(%{observer: pid}, event, task), do: send(pid, {:fi, event, self(), task})

  defp wire(payload), do: payload |> Jason.encode!() |> Jason.decode!()
end
