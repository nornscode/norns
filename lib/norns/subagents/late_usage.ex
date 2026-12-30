defmodule Norns.Subagents.LateUsage do
  @moduledoc """
  Waits for the LLM calls a subagent process gave up on (cancel, timeout,
  supersede) after that process stops idle, and logs what each one cost on
  the run that made it (guarantee 7, docs/reliability-g7.md).

  A process that stops idle hands its outstanding calls here
  (`Norns.Subagents.Process`, "Idle lifecycle") and has the worker registry
  send their answers here in its place. An answer is logged as the process
  would have: an `llm_response` marked `late`, usage only, and the run's
  token columns raised by that much. A call that does not answer within
  `wait_ms` (one hour) is forgotten with a warning.

  This is for a process that stops on purpose. A process that dies holds
  its calls to the end, and their answers reach nobody
  (`Norns.Workers.WorkerRegistry` warns; that is recovery's to settle).
  """

  use GenServer

  require Logger

  alias Norns.Repo
  alias Norns.Runs
  alias Norns.Runtime.Events

  @defaults [wait_ms: 3_600_000, sweep_ms: 60_000]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Take `entries` (task id → what the call was for) until they answer."
  def adopt(entries) when map_size(entries) == 0, do: :ok
  def adopt(entries), do: GenServer.call(__MODULE__, {:adopt, entries})

  @doc "Stop waiting for `task_ids`: their answers went elsewhere."
  def forget([]), do: :ok
  def forget(task_ids), do: GenServer.cast(__MODULE__, {:forget, task_ids})

  @doc "Task ids still waited for."
  def waiting, do: GenServer.call(__MODULE__, :waiting)

  @doc """
  The `llm_response` a late answer is logged as: what it cost and nothing
  of what it said. `entry` is what the process kept when it gave the call
  up (`run_id`, `step`, `reason`, `model`, `compaction`).
  """
  def payload(entry, resp) do
    usage = usage(resp["usage"])

    model =
      case resp["model"] do
        served when is_binary(served) and served != "" -> served
        _ -> entry.model
      end

    %{
      "content" => "",
      "tool_calls" => [],
      "finish_reason" => resp["finish_reason"],
      "usage" => usage,
      "model" => model,
      "step" => entry.step,
      "late" => entry.reason
    }
    |> Map.merge(if(entry.compaction, do: %{"compaction" => true}, else: %{}))
    |> Map.merge(if(entry.reason == "superseded", do: %{"superseded" => true}, else: %{}))
    |> Map.merge(if(resp["shared_worker"] == true, do: %{"shared_worker" => true}, else: %{}))
    |> Map.merge(if(resp["own_key"] == true, do: %{"own_key" => true}, else: %{}))
  end

  @doc """
  Log a late answer on a run no process holds: the event, then the token
  columns raised in place, so two late answers cannot overwrite each other.
  """
  def record_on_row(run_id, payload) do
    with %Runs.Run{} = run <- Runs.get_run(run_id),
         {:ok, event} <- Events.llm_response(payload),
         {:ok, _} <- Runs.append_event(run, event) do
      usage = payload["usage"]
      import Ecto.Query

      from(r in Runs.Run, where: r.id == ^run_id)
      |> Repo.update_all(inc: [input_tokens: usage["input_tokens"] || 0, output_tokens: usage["output_tokens"] || 0])

      :ok
    end
  end

  defp usage(usage) do
    usage = if is_map(usage), do: usage, else: %{}
    base = %{"input_tokens" => usage["input_tokens"] || 0, "output_tokens" => usage["output_tokens"] || 0}

    Enum.reduce(["cache_read_tokens", "cache_write_tokens"], base, fn key, acc ->
      case usage[key] do
        n when is_integer(n) -> Map.put(acc, key, n)
        _ -> acc
      end
    end)
  end

  # -- Callbacks --

  @impl true
  def init(_opts) do
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:adopt, entries}, _from, state) do
    now = now()
    {:reply, :ok, Enum.reduce(entries, state, fn {id, entry}, acc -> Map.put(acc, id, {entry, now}) end)}
  end

  def handle_call(:waiting, _from, state), do: {:reply, Map.keys(state), state}

  @impl true
  def handle_cast({:forget, ids}, state), do: {:noreply, Map.drop(state, ids)}

  @impl true
  def handle_info({:task_result, task_id, result}, state) do
    case Map.pop(state, task_id) do
      {{entry, _at}, state} ->
        record(entry, result)
        {:noreply, state}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info(:sweep, state) do
    cutoff = now() - config(:wait_ms)
    {expired, kept} = Map.split_with(state, fn {_id, {_entry, at}} -> at < cutoff end)

    Enum.each(expired, fn {id, {entry, _}} ->
      Logger.warning("LLM call #{id} of run #{entry.run_id} never answered after its process stopped idle; its usage is not known")
    end)

    schedule_sweep()
    {:noreply, kept}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp record(entry, {:ok, %{} = resp}) do
    case record_on_row(entry.run_id, payload(entry, resp)) do
      :ok -> :ok
      other -> Logger.warning("Late LLM answer for run #{entry.run_id} not logged: #{inspect(other)}")
    end
  end

  # An error carries no usage.
  defp record(_entry, _result), do: :ok

  defp config(key), do: Keyword.get(Application.get_env(:norns, __MODULE__, []), key, @defaults[key])
  defp now, do: System.monotonic_time(:millisecond)
  defp schedule_sweep, do: Process.send_after(self(), :sweep, config(:sweep_ms))
end
