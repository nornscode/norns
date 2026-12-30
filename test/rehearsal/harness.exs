# The rehearsal's independent harness. It pushes the steward's definition,
# sends work through the public API, answers approvals after a delay, and
# writes what it expects, what it replied and its own heartbeat to the
# ledger, before acting. It never reads Norns' database.
#
#   elixir harness.exs
#
# Environment:
#   NORNS_URL (http://app:4000), NORNS_TOKEN, LEDGER (dir), REHEARSAL (dir with steward.json)
#   SCENARIO   a JSON file of work items (the smoke run), or unset with
#   SEED, WORK_EVERY_S to generate a seeded mix (the long run)
#   DURATION_S how long to issue work; QUIESCE_S how long to wait for it to finish
#   HEARTBEAT_S (harness beat), SNAPSHOT_S (runs snapshot)
#
# LEDGER must be empty: the harness refuses one that holds an earlier
# run's plan, done or expected file. Before any work goes out it writes
# plan.json: its start time and every planned item, so a reconciliation
# can tell work never sent from work never planned.
#
# Work item: %{"work_id", "kind" (effect|approve|delegate|wait|slow), "at" (s),
#   "delay" (approve: seconds after the question appears), "seconds" (wait/slow),
#   "duplicate" (approve: send the reply twice), "conversation" (default work_id),
#   "after" (work_id that must finish first), "stale_to" (work_id: when this
#   item's question opens, send a reply to that earlier run)}

Code.require_file("lib.exs", __DIR__)

defmodule Rehearsal.Harness do
  alias Rehearsal.{Env, HTTP, Ledger}

  @terminal ~w(completed failed cancelled superseded)
  @active ~w(pending running waiting)
  # A refused answer is retried this long before it counts against the contract.
  @refusal_window_ms 60_000
  # GET /api/v2/runs returns the newest `limit` rows and has no cursor. A
  # status query that comes back full may have dropped rows, so the
  # snapshot is marked incomplete.
  @snapshot_limit 5_000
  # Every item's deadline is at least this far past its send.
  @deadline_base_s 900

  def main do
    HTTP.start()
    check_fresh_ledger!(Env.get("LEDGER", "/ledger"))
    state = %{started: now_ms(), api_up: nil, beat_at: nil, snap_at: nil, health_at: nil, items: load_items(), subagent: nil, runs: %{}}
    state = bootstrap(state)
    write_plan(state)
    Ledger.log("harness", "#{map_size(state.items)} work items; duration #{Env.int("DURATION_S", 300)}s")
    loop(%{state | started: now_ms()})
  end

  @doc false
  def check_fresh_ledger!(dir) do
    case Enum.filter(["plan.json", "done.json", "expected.jsonl"], &File.exists?(Path.join(dir, &1))) do
      [] -> :ok
      stale -> raise "ledger #{dir} already holds #{Enum.join(stale, ", ")}: give each run an empty ledger"
    end
  end

  defp write_plan(state) do
    items =
      state.items
      |> Map.values()
      |> Enum.sort_by(&{&1["at"], &1["work_id"]})
      |> Enum.map(&(&1 |> Map.drop(["state"]) |> Map.put("expect_effects", 1) |> Map.put("deadline_s", deadline_s(&1))))

    plan = %{
      "started_at" => Ledger.now(),
      "duration_s" => Env.int("DURATION_S", 300),
      "quiesce_s" => Env.int("QUIESCE_S", 300),
      "heartbeat_s" => Env.int("HEARTBEAT_S", 15),
      "items" => items
    }

    File.write!(Path.join(Env.get("LEDGER", "/ledger"), "plan.json"), JSON.encode!(plan))
  end

  # -- setup --

  defp bootstrap(state) do
    state = wait_api(state)
    definition = JSON.decode!(File.read!(Path.join(Env.get("REHEARSAL", "/rehearsal"), "steward.json")))
    {:ok, 200, %{"data" => data}} = api(:put, "/api/v2/agents/steward", definition)
    steward = Enum.find(data["subagents"], &(&1["name"] == "steward"))
    Ledger.log("harness", "steward definition version #{data["version"]} (changed: #{data["changed"]})")

    {:ok, 200, %{"data" => triggers}} = api(:get, "/api/v2/triggers")

    unless Enum.any?(triggers, &(&1["name"] == "steward-heartbeat")) do
      {:ok, 201, _} =
        api(:post, "/api/v2/triggers", %{"name" => "steward-heartbeat", "subagent_id" => steward["id"], "cron" => "* * * * *", "message" => "heartbeat"})
    end

    %{state | subagent: steward["id"]}
  end

  defp wait_api(state) do
    state = health(%{state | health_at: nil})
    if state.api_up, do: state, else: (Process.sleep(2_000) && wait_api(state))
  end

  defp load_items do
    items =
      case System.get_env("SCENARIO") do
        blank when blank in [nil, ""] -> generate(Env.int("SEED", 1), Env.int("DURATION_S", 259_200), Env.int("WORK_EVERY_S", 120))
        path -> JSON.decode!(File.read!(path))
      end

    Map.new(items, fn item -> {item["work_id"], Map.merge(%{"conversation" => item["work_id"], "state" => "pending"}, item)} end)
  end

  # The long run's mix, reproducible from the seed. Every item's deadline
  # (send time + `deadline_s/1`) falls inside the duration: a delay or
  # length that would run past it is replaced by the longest that fits,
  # and no work is planned once even the shortest would not.
  @doc false
  def generate(seed, duration, every) do
    :rand.seed(:exsss, {seed, seed * 7, seed * 13})
    delays = [30, 600, 7_200, 25_200]
    waits = [60, 900, 3_600]
    slows = [5, 30, 120]
    last = duration - @deadline_base_s - 60

    for {t, i} <- Enum.with_index(Stream.iterate(30, &(&1 + every)) |> Enum.take_while(&(&1 <= last))) do
      id = "g#{i}"
      fit = fn options -> fitting(options, t, duration) end

      case :rand.uniform(100) do
        n when n <= 35 -> %{"work_id" => id, "kind" => "effect", "at" => t}
        n when n <= 60 -> %{"work_id" => id, "kind" => "approve", "at" => t, "delay" => fit.(delays), "duplicate" => :rand.uniform(10) == 1}
        n when n <= 75 -> %{"work_id" => id, "kind" => "delegate", "at" => t}
        n when n <= 85 -> %{"work_id" => id, "kind" => "wait", "at" => t, "seconds" => fit.(waits)}
        n when n <= 95 -> %{"work_id" => id, "kind" => "slow", "at" => t, "seconds" => fit.(slows)}
        _ -> %{"work_id" => id, "kind" => "approve", "at" => t, "delay" => 30, "conversation" => "pair-#{i - 1}", "stale_to" => "g#{i - 1}", "after" => "g#{i - 1}"}
      end
    end
    |> fix_pairs()
  end

  # A seeded pick among the options that keep the deadline inside the
  # duration, else the shortest (which fits: see `last` above).
  defp fitting(options, t, duration) do
    pick = Enum.random(options)

    if t + @deadline_base_s + pick <= duration,
      do: pick,
      else: options |> Enum.filter(&(t + @deadline_base_s + &1 <= duration)) |> Enum.max(fn -> Enum.min(options) end)
  end

  # A stale reply goes to the run before this one in the same conversation,
  # so the pair must share one: the item takes its target's conversation,
  # and a target that is not already in a chain starts "pair-<n>". Going in
  # order carries it along a chain of stale items. An item whose target is
  # not an approval is no stale item.
  defp fix_pairs(items) do
    by_id = Map.new(items, &{&1["work_id"], &1})
    targets = for %{"stale_to" => prev} <- items, match?(%{"kind" => "approve"}, by_id[prev]), into: MapSet.new(), do: prev

    {items, _} =
      Enum.map_reduce(items, %{}, fn item, convs ->
        id = item["work_id"]

        item =
          case item do
            %{"stale_to" => prev} ->
              if Map.has_key?(convs, prev) and match?(%{"kind" => "approve"}, by_id[prev]),
                do: Map.put(item, "conversation", convs[prev]),
                else: item |> Map.drop(["stale_to", "after"]) |> Map.put("conversation", own_conversation(id, targets))

            _ ->
              Map.put(item, "conversation", own_conversation(id, targets))
          end

        {item, Map.put(convs, id, item["conversation"])}
      end)

    items
  end

  defp own_conversation(id, targets),
    do: if(MapSet.member?(targets, id), do: "pair-" <> String.trim_leading(id, "g"), else: id)

  # -- the loop --

  defp loop(state) do
    state = state |> health() |> beat() |> issue() |> poll() |> reply_due() |> snapshot(false)
    elapsed = div(now_ms() - state.started, 1_000)
    duration = Env.int("DURATION_S", 300)

    cond do
      elapsed >= duration + Env.int("QUIESCE_S", 300) -> finish(state, "quiesce timeout")
      elapsed >= duration and Enum.all?(state.items, fn {_, i} -> i["state"] in ["done", "unsent"] end) -> finish(state, "all work finished")
      true -> Process.sleep(1_000) && loop(state)
    end
  end

  # done.json first, then the final snapshot: a snapshot taken after the
  # harness stopped is what --final reconciles.
  defp finish(state, why) do
    open = for {id, i} <- state.items, i["state"] != "done", do: %{"work_id" => id, "state" => i["state"], "run_id" => i["run_id"]}
    File.write!(Path.join(Env.get("LEDGER", "/ledger"), "done.json"), JSON.encode!(%{"ts" => Ledger.now(), "why" => why, "open" => open}))
    snapshot(state, true)
    Ledger.log("harness", "finished: #{why}; #{length(open)} item(s) not done")
  end

  defp health(state) do
    if not due?(state.health_at, 2_000) do
      state
    else
      up? = match?({:ok, 200, _}, api(:get, "/api/v2/agents"))

      if up? != state.api_up do
        Ledger.append("observations.jsonl", %{"event" => if(up?, do: "api_up", else: "api_down")})
        Ledger.log("harness", if(up?, do: "API up", else: "API down"))
      end

      %{state | api_up: up?, health_at: now_ms()}
    end
  end

  defp beat(state) do
    if due?(state.beat_at, Env.int("HEARTBEAT_S", 15) * 1_000) do
      Ledger.append("heartbeat.jsonl", %{"source" => "harness", "api_up" => state.api_up})
      %{state | beat_at: now_ms()}
    else
      state
    end
  end

  # -- work --

  defp issue(state) do
    elapsed = div(now_ms() - state.started, 1_000)

    due =
      for {id, %{"state" => "pending"} = item} <- state.items,
          item["at"] <= elapsed,
          ready?(state, item["after"]),
          do: id

    Enum.reduce(due, state, fn id, acc -> send_work(acc, acc.items[id]) end)
  end

  defp ready?(_state, nil), do: true
  defp ready?(state, id), do: get_in(state.items, [id, "state"]) == "done"

  defp send_work(state, item) do
    id = item["work_id"]

    unless item["intent_logged"] do
      Ledger.append("expected.jsonl", %{
        "work_id" => id,
        "kind" => item["kind"],
        "expect_effects" => 1,
        "deadline" => DateTime.utc_now() |> DateTime.add(deadline_s(item), :second) |> DateTime.to_iso8601()
      })
    end

    item = Map.put(item, "intent_logged", true)

    case api(:post, "/api/v2/subagents/#{state.subagent}/messages", %{"content" => command(item), "conversation_key" => item["conversation"]}) do
      {:ok, 202, %{"run_id" => run_id}} ->
        Ledger.append("expected.jsonl", %{"work_id" => id, "run_id" => run_id})
        Ledger.log("harness", "sent #{id} (#{item["kind"]}) as run #{run_id}")
        put_item(state, Map.merge(item, %{"state" => "sent", "run_id" => run_id}))

      other ->
        # Core down or busy: try again next tick. The expectation stands.
        Ledger.append("observations.jsonl", %{"event" => "send_failed", "work_id" => id, "result" => inspect(other)})
        put_item(state, item)
    end
  end

  defp command(%{"kind" => "wait"} = i), do: "wait #{i["work_id"]} #{i["seconds"]}"
  defp command(%{"kind" => "slow"} = i), do: "slow #{i["work_id"]} #{i["seconds"]}"
  defp command(%{"kind" => kind} = i), do: "#{kind} #{i["work_id"]}"

  @doc false
  def deadline_s(item), do: @deadline_base_s + (item["delay"] || 0) + (item["seconds"] || 0)

  defp poll(state) do
    Enum.reduce(state.items, state, fn
      {_id, %{"state" => s, "run_id" => run_id} = item}, acc when s in ["sent", "replied"] ->
        if due?(item["polled_at"], 3_000), do: poll_one(acc, item, run_id), else: acc

      _, acc ->
        acc
    end)
  end

  defp poll_one(state, item, run_id) do
    item = Map.put(item, "polled_at", now_ms())

    case api(:get, "/api/v2/runs/#{run_id}") do
      {:ok, 200, %{"data" => run}} ->
        cond do
          run["status"] in @terminal ->
            Ledger.append("observations.jsonl", %{"event" => "terminal", "work_id" => item["work_id"], "run_id" => run_id, "status" => run["status"], "output" => run["output"]})
            put_item(state, Map.put(item, "state", "done"))

          run["status"] == "waiting" and is_map(run["waiting_for"]) and is_nil(item["reply_at"]) ->
            question = run["waiting_for"]["tool_call_id"]
            Ledger.append("observations.jsonl", %{
              "event" => "waiting",
              "work_id" => item["work_id"],
              "run_id" => run_id,
              "conversation" => item["conversation"],
              "tool_call_id" => question
            })
            state = if item["stale_to"], do: stale_reply(state, item), else: state
            put_item(state, Map.merge(item, %{"reply_at" => now_ms() + (item["delay"] || 0) * 1_000, "question" => question}))

          true ->
            put_item(state, item)
        end

      _ ->
        put_item(state, item)
    end
  end

  defp reply_due(state) do
    Enum.reduce(state.items, state, fn
      {_id, %{"state" => "sent", "reply_at" => at} = item}, acc when is_integer(at) ->
        if now_ms() >= at, do: answer(acc, item), else: acc

      _, acc ->
        acc
    end)
  end

  defp answer(state, item) do
    body = %{"answer" => "yes"}

    case api(:post, "/api/v2/runs/#{item["run_id"]}/reply", body) do
      {:ok, 202, _} ->
        record_reply(item, "answer", 202)
        if item["duplicate"], do: duplicate(item)
        put_item(state, Map.put(item, "state", "replied"))

      {:ok, status, resp} ->
        first = item["refused_since"] || now_ms()
        refusals = (item["refusals"] || 0) + 1
        Ledger.append("observations.jsonl", %{"event" => "reply_refused", "work_id" => item["work_id"], "status" => status, "body" => inspect(resp)})

        if now_ms() - first > @refusal_window_ms do
          # Refused for a minute: the question is not answerable. Recorded
          # against the contract, and not tried again.
          record_reply(item, "answer", status, refusals)
          put_item(state, Map.merge(item, %{"state" => "replied", "refusals" => refusals}))
        else
          put_item(state, Map.merge(item, %{"refused_since" => first, "refusals" => refusals, "reply_at" => now_ms() + 5_000}))
        end

      {:error, reason} ->
        # Core unreachable: the reply never arrived, so it is not a refusal.
        # It is tried again; one that never gets through leaves the item
        # with no answer on record, which the final reconciliation fails.
        Ledger.append("observations.jsonl", %{"event" => "reply_transport_error", "work_id" => item["work_id"], "intent" => "answer", "error" => inspect(reason)})
        put_item(state, Map.put(item, "reply_at", now_ms() + 5_000))
    end
  end

  defp duplicate(item) do
    case api(:post, "/api/v2/runs/#{item["run_id"]}/reply", %{"answer" => "yes"}) do
      {:ok, status, _} -> record_reply(item, "duplicate", status)
      {:error, reason} -> record_reply(item, "duplicate", nil, 0, nil, inspect(reason))
    end
  end

  defp stale_reply(state, item) do
    case state.items[item["stale_to"]] do
      %{"run_id" => earlier} when not is_nil(earlier) ->
        case api(:post, "/api/v2/runs/#{earlier}/reply", %{"answer" => "stale answer meant for #{item["stale_to"]}"}) do
          {:ok, status, _} -> record_reply(%{item | "run_id" => earlier}, "stale", status, 0, item["run_id"])
          {:error, reason} -> record_reply(%{item | "run_id" => earlier}, "stale", nil, 0, item["run_id"], inspect(reason))
        end

      _ ->
        :ok
    end

    state
  end

  # A reply that never reached core is recorded with no status and the
  # transport error, so it counts against the contract.
  defp record_reply(item, intent, status, refusals \\ 0, open_run \\ nil, error \\ nil) do
    Ledger.append("replies.jsonl", %{
      "work_id" => item["work_id"],
      "run_id" => item["run_id"],
      "tool_call_id" => item["question"],
      "intent" => intent,
      "http_status" => status,
      "error" => error,
      "refused_attempts" => refusals,
      "open_run_id" => open_run
    })
  end

  defp snapshot(state, final?) do
    if final? or due?(state.snap_at, Env.int("SNAPSHOT_S", 30) * 1_000) do
      dir = Env.get("LEDGER", "/ledger")
      taken_at = Ledger.now()
      {snap, cache} = take_snapshot(known_run_ids(state, dir), state.runs)
      body = JSON.encode!(Map.put(snap, "taken_at", taken_at))
      File.write!(Path.join(dir, "runs-latest.json"), body)
      if final?, do: File.write!(Path.join(dir, "runs-final.json"), body)
      %{state | snap_at: now_ms(), runs: cache}
    else
      state
    end
  end

  # The runs a reconciliation must see: every run the harness started, and
  # every run the worker's effects name (a delegation's child acts, and
  # its row carries the parent).
  defp known_run_ids(state, dir) do
    started = for {_, %{"run_id" => id}} <- state.items, not is_nil(id), do: id
    acted = for e <- Ledger.read(Path.join(dir, "effects.jsonl")), is_integer(e["run_id"]), do: e["run_id"]
    Enum.uniq(started ++ acted)
  end

  @doc """
  A complete snapshot: every active row (one query per status), and each
  known run by id. Terminal rows are cached, since they no longer change.
  `complete` is false when a status query came back full or a fetch failed.
  """
  def take_snapshot(known_ids, cache) do
    {active, complete?} =
      Enum.reduce(@active, {%{}, true}, fn status, {acc, ok} ->
        case api(:get, "/api/v2/runs?status=#{status}&limit=#{@snapshot_limit}") do
          {:ok, 200, %{"data" => runs}} -> {Enum.into(runs, acc, &{&1["id"], &1}), ok and length(runs) < @snapshot_limit}
          _ -> {acc, false}
        end
      end)

    {rows, cache, complete?} =
      Enum.reduce(known_ids, {active, cache, complete?}, fn id, {rows, cache, ok} ->
        cond do
          Map.has_key?(rows, id) ->
            {rows, cache, ok}

          Map.has_key?(cache, id) ->
            {Map.put(rows, id, cache[id]), cache, ok}

          true ->
            case api(:get, "/api/v2/runs/#{id}") do
              {:ok, 200, %{"data" => run}} ->
                cache = if run["status"] in @terminal, do: Map.put(cache, id, run), else: cache
                {Map.put(rows, id, run), cache, ok}

              _ ->
                {rows, cache, false}
            end
        end
      end)

    {%{"complete" => complete?, "data" => rows |> Map.values() |> Enum.sort_by(& &1["id"])}, cache}
  end

  defp put_item(state, item), do: put_in(state.items[item["work_id"]], item)

  # Tests put a function in place of the HTTP client.
  defp api(method, path, body \\ nil) do
    case :persistent_term.get({__MODULE__, :api}, nil) do
      nil -> HTTP.request(method, Env.get("NORNS_URL", "http://app:4000") <> path, Env.get("NORNS_TOKEN"), body)
      fake -> fake.(method, path, body)
    end
  end

  # Monotonic time can be negative, so "never" is nil, not 0.
  defp due?(nil, _ms), do: true
  defp due?(last, ms), do: now_ms() - last >= ms

  defp now_ms, do: System.monotonic_time(:millisecond)
end

unless System.get_env("REHEARSAL_NO_MAIN") == "1", do: Rehearsal.Harness.main()
