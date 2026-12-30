# The rehearsal's external worker. It connects to core's worker WebSocket
# like any outside worker, serves the steward's model with a deterministic
# script, and performs harmless synthetic effects: lines in the ledger.
#
#   elixir worker.exs
#
# Environment: NORNS_HOST, NORNS_PORT, NORNS_TOKEN, WORKER_ID, WORKER_AGENTS
# (comma-separated Agent names, default "steward"), LEDGER (dir),
# STATE (dir, the worker's own memory of keys it acted on), DEDUPE
# ("true" to answer a known idempotency key with `duplicate: true` rather
# than act again).
#
# The model is a pure function of the run's messages, so a run replayed
# after a crash gets the same decisions. The last user message is the
# command:
#
#   heartbeat                -> heartbeat tool, then "beat"
#   effect W                 -> ledger_effect(W), then "done W"
#   approve W                -> ask_human; "yes" -> ledger_effect(W); else "declined W"
#   delegate W               -> launch_agent(steward-helper, "effect W")
#   wait W S                 -> wait(S), then ledger_effect(W)
#   slow W S                 -> slow_effect(W, S): acts at once, acknowledges S seconds later

Code.require_file("lib.exs", __DIR__)

defmodule Rehearsal.Model do
  def step(task) do
    messages = task["messages"] || []
    {before, rest} = split_at_last_command(messages)
    command = before |> List.last() |> content() |> String.split()
    last = List.last(rest)
    n = length(rest)

    case {command, last && last["role"], last && tool_kind(last)} do
      {_, nil, _} -> first(command, n)
      {["approve", w], "tool", "ask"} -> if String.trim(content(last)) == "yes", do: call(n, "eff", "ledger_effect", %{"work_id" => w}), else: text("declined #{w}")
      {["wait", w, _], "tool", "wait"} -> call(n, "eff", "ledger_effect", %{"work_id" => w})
      {["heartbeat"], "tool", _} -> text("beat")
      {[_, w | _], "tool", _} -> text("done #{w}")
      _ -> text("nothing to do")
    end
  end

  defp first(["heartbeat"], n), do: call(n, "hb", "heartbeat", %{})
  defp first(["effect", w], n), do: call(n, "eff", "ledger_effect", %{"work_id" => w})
  defp first(["approve", w], n), do: call(n, "ask", "ask_human", %{"question" => "Approve #{w}?"})
  defp first(["delegate", w], n), do: call(n, "launch", "launch_agent", %{"agent_name" => "steward-helper", "message" => "effect #{w}"})
  defp first(["wait", _w, s], n), do: call(n, "wait", "wait", %{"seconds" => String.to_integer(s), "reason" => "rehearsal wait"})
  defp first(["slow", w, s], n), do: call(n, "slow", "slow_effect", %{"work_id" => w, "seconds" => String.to_integer(s)})
  defp first(other, _n), do: text("unknown command #{inspect(other)}")

  # Tool call ids carry their kind, so a result is recognised without
  # relying on the tool message's name.
  defp call(n, kind, tool, args) do
    %{
      "status" => "ok",
      "content" => "",
      "finish_reason" => "tool_call",
      "tool_calls" => [%{"id" => "#{kind}-#{n}", "name" => tool, "arguments" => args}],
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
  end

  defp text(t),
    do: %{"status" => "ok", "content" => t, "final_output" => t, "finish_reason" => "stop", "usage" => %{"input_tokens" => 10, "output_tokens" => 5}}

  defp tool_kind(%{"tool_call_id" => id}) when is_binary(id), do: id |> String.split("-") |> hd()
  defp tool_kind(_), do: nil

  defp split_at_last_command(messages) do
    case Enum.find_index(Enum.reverse(messages), &(&1["role"] == "user" and is_binary(&1["content"]))) do
      nil -> {messages, []}
      i -> Enum.split(messages, length(messages) - i)
    end
  end

  defp content(nil), do: ""
  defp content(%{"content" => c}) when is_binary(c), do: c
  defp content(%{"content" => c}), do: JSON.encode!(c)
  defp content(_), do: ""
end

defmodule Rehearsal.Worker do
  alias Rehearsal.{Channel, Env, Ledger, Model, WS}

  @tools [
    %{"name" => "ledger_effect", "description" => "Record a harmless synthetic effect", "input_schema" => %{"type" => "object"}},
    %{"name" => "heartbeat", "description" => "Record the steward's heartbeat", "input_schema" => %{"type" => "object"}},
    %{"name" => "slow_effect", "description" => "Act now, acknowledge later", "input_schema" => %{"type" => "object"}}
  ]

  def main do
    id = Env.get("WORKER_ID", "rehearsal-worker")
    keys = load_keys(id)
    Ledger.log(id, "starting; #{MapSet.size(keys)} remembered keys; dedupe=#{dedupe?()}")
    loop(id, keys, 0)
  end

  defp loop(id, keys, attempt) do
    path = "/worker/websocket?vsn=2.0.0&token=" <> URI.encode_www_form(Env.get("NORNS_TOKEN"))

    case WS.connect(Env.get("NORNS_HOST", "app"), Env.int("NORNS_PORT", 4000), path) do
      {:ok, ws} ->
        case join(ws, id) do
          {:ok, ws, early} ->
            Ledger.append("workers.jsonl", %{"worker_id" => id, "event" => "joined"})
            Ledger.log(id, "joined worker:lobby")
            state = %{ws: ws, id: id, keys: keys, ref: 10, beat_at: now_ms()}
            # Core hands a reconnecting worker its queued tasks at join, so
            # they can arrive in the same read as the join reply.
            state = Enum.reduce(early, state, &handle/2)
            keys = serve(state)
            Ledger.append("workers.jsonl", %{"worker_id" => id, "event" => "disconnected"})
            loop(id, keys, 0)

          {:error, reason} ->
            Ledger.log(id, "join refused: #{inspect(reason)}")
            backoff(id, keys, attempt)
        end

      {:error, reason} ->
        Ledger.log(id, "connect failed: #{inspect(reason)}")
        backoff(id, keys, attempt)
    end
  end

  defp backoff(id, keys, attempt) do
    Process.sleep(min(1_000 * (attempt + 1), 5_000))
    loop(id, keys, attempt + 1)
  end

  defp join(ws, id) do
    # Without "agents" a worker serves only the account's Default Agent, so
    # it names the Agents it serves (by name or id; "all" for every one).
    agents =
      case Env.get("WORKER_AGENTS", "steward") do
        "all" -> "all"
        names -> String.split(names, ",", trim: true)
      end

    payload = %{"worker_id" => id, "tools" => @tools, "capabilities" => ["llm", "tools"], "agents" => agents}
    :ok = WS.send_text(ws, Channel.encode("1", "1", "worker:lobby", "phx_join", payload))
    await_join(ws, now_ms() + 10_000, [])
  end

  # Everything that is not the join reply is kept, in order, for serve.
  defp await_join(ws, deadline, early) do
    case WS.recv(ws, 500) do
      {:ok, texts, ws} ->
        messages = Enum.map(texts, &Channel.decode/1)
        {replies, others} = Enum.split_with(messages, &(&1.ref == "1" and &1.event == "phx_reply"))
        early = early ++ others

        case replies do
          [%{payload: %{"status" => "ok"}} | _] -> {:ok, ws, early}
          [%{payload: payload} | _] -> {:error, payload}
          [] -> if now_ms() > deadline, do: {:error, :join_timeout}, else: await_join(ws, deadline, early)
        end

      {:closed, reason} ->
        {:error, reason}
    end
  end

  defp serve(state) do
    state = flush_outbox(state)
    state = if now_ms() - state.beat_at > 20_000, do: channel_heartbeat(state), else: state

    case WS.recv(state.ws, 200) do
      {:ok, texts, ws} ->
        state = Enum.reduce(texts, %{state | ws: ws}, &handle(Channel.decode(&1), &2))
        if state[:closed], do: state.keys, else: serve(state)

      {:closed, reason} ->
        Ledger.log(state.id, "connection closed: #{inspect(reason)}")
        state.keys
    end
  end

  defp handle(%{event: "llm_task", payload: task}, state) do
    result = Model.step(task)
    Ledger.append("llm.jsonl", %{"worker_id" => state.id, "run_id" => task["run_id"], "step" => task["step"], "decision" => decision(result)})
    push(state, Map.put(result, "task_id", task["task_id"]))
  end

  defp handle(%{event: "tool_task", payload: task}, state) do
    key = task["idempotency_key"]
    tool = task["tool_name"]
    input = task["input"] || %{}
    base = %{"worker_id" => state.id, "tool" => tool, "idempotency_key" => key, "run_id" => task["run_id"], "task_id" => task["task_id"], "work_id" => input["work_id"]}
    Ledger.append("deliveries.jsonl", base)

    cond do
      dedupe?() and key != nil and MapSet.member?(state.keys, key) ->
        Ledger.append("effects.jsonl", Map.put(base, "duplicate", true))
        push(state, %{"task_id" => task["task_id"], "status" => "ok", "result" => "already done", "duplicate" => true})

      true ->
        state = remember(state, key)

        case tool do
          "heartbeat" ->
            Ledger.append("heartbeat.jsonl", Map.merge(base, %{"source" => "steward"}))
            push(state, ok(task, "beat"))

          "slow_effect" ->
            Ledger.append("effects.jsonl", base)
            me = self()
            seconds = input["seconds"] || 10
            spawn(fn -> Process.sleep(seconds * 1_000) && send(me, {:outbox, ok(task, "slow effect done")}) end)
            state

          _ ->
            Ledger.append("effects.jsonl", base)
            push(state, ok(task, "effect done"))
        end
    end
  end

  defp handle(%{event: event}, state) when event in ["phx_error", "phx_close"] do
    Ledger.log(state.id, "channel #{event}")
    Map.put(state, :closed, true)
  end

  defp handle(_message, state), do: state

  defp ok(task, result), do: %{"task_id" => task["task_id"], "status" => "ok", "result" => result}

  defp push(state, payload) do
    ref = state.ref + 1
    WS.send_text(state.ws, Channel.encode("1", to_string(ref), "worker:lobby", "tool_result", payload))
    %{state | ref: ref}
  end

  defp flush_outbox(state) do
    receive do
      {:outbox, payload} -> state |> push(payload) |> flush_outbox()
    after
      0 -> state
    end
  end

  defp channel_heartbeat(state) do
    ref = state.ref + 1
    WS.send_text(state.ws, Channel.encode(nil, to_string(ref), "phoenix", "heartbeat", %{}))
    %{state | ref: ref, beat_at: now_ms()}
  end

  defp remember(state, nil), do: state

  defp remember(state, key) do
    # Durable before the effect is acknowledged: a restarted worker must
    # still recognise the key.
    path = Path.join(Env.get("STATE", "/state"), "#{state.id}.keys")
    {:ok, f} = :file.open(String.to_charlist(path), [:append, :raw, :binary])
    :ok = :file.write(f, key <> "\n")
    :ok = :file.sync(f)
    :ok = :file.close(f)
    %{state | keys: MapSet.put(state.keys, key)}
  end

  defp load_keys(id) do
    case File.read(Path.join(Env.get("STATE", "/state"), "#{id}.keys")) do
      {:ok, body} -> body |> String.split("\n", trim: true) |> MapSet.new()
      _ -> MapSet.new()
    end
  end

  defp decision(%{"tool_calls" => [call | _]}), do: call["name"]
  defp decision(%{"content" => text}), do: "text: " <> text

  defp dedupe?, do: Env.get("DEDUPE", "true") == "true"
  defp now_ms, do: System.monotonic_time(:millisecond)
end

Rehearsal.Worker.main()
