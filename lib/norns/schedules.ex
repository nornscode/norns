defmodule Norns.Schedules do
  @moduledoc """
  Schedules a subagent makes for itself: the `schedule`, `list_schedules` and
  `cancel_schedule` built-ins.

  A schedule is a trigger (`Norns.Triggers.Trigger`) with `self_scheduled`
  set, so the scheduler, the dashboard and the API already know it. It is
  either one-time (`at` or `in_minutes`, kind `"once"`) or recurring (`cron`
  read in `timezone`, kind `"schedule"`), and it is bound to the
  conversation of the run that made it: the follow-up carries on that
  conversation, and when that run came in through a connection the reply
  goes back to the same address.

  ## Limits

  Counted per Agent, over the schedules of all its subagents, so a confused
  subagent cannot fill the scheduler:

    * `max_active` (default #{20}) — enabled schedules at once.
    * `min_interval_minutes` (default #{15}) — the shortest gap between
      two firings of a recurring schedule.
    * `max_days_ahead` (default #{400}) — how far out a one-time schedule
      may be.

  Set them under `config :norns, Norns.Schedules`.

  A subagent sees and cancels only its own schedules. Triggers people make
  through the API are theirs, not the subagent's, and are not listed.
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Triggers
  alias Norns.Triggers.{Trigger, Zones}

  @defaults [max_active: 20, min_interval_minutes: 15, max_days_ahead: 400]

  # How far ahead a recurring schedule's firings are checked for the
  # minimum gap: a month covers minute, hour and weekday patterns.
  @gap_horizon_days 31

  # The connection fields of a run's origin that say where to answer.
  @reply_keys ~w(connection_id connection channel address source)

  @doc "The limits in force: `config :norns, Norns.Schedules` over the defaults."
  def limits do
    Keyword.merge(@defaults, Application.get_env(:norns, __MODULE__, []))
  end

  @doc """
  Make a schedule for the subagent of `ctx` from the tool call's `args`.

  `ctx` carries `:account_id`, `:subagent` (with `agent_id`), `:run` (the
  run making it), `:conversation_key` and `:tool_call_id`. A call replayed
  after a crash returns the schedule it made the first time.

  `{:ok, map}` describing the schedule, or `{:error, message}` for the model.
  """
  def create(ctx, args) when is_map(args) do
    case existing(ctx) do
      %Trigger{} = trigger ->
        {:ok, describe(trigger)}

      nil ->
        with {:ok, message} <- message(args),
             {:ok, attrs} <- timing(args),
             :ok <- check_active(ctx.subagent.agent_id) do
          attrs =
            Map.merge(attrs, %{
              account_id: ctx.account_id,
              subagent_id: ctx.subagent.id,
              name: label(args),
              message: message,
              conversation_key: ctx.conversation_key
            })

          made_by = %{
            run_id: ctx.run && ctx.run.id,
            tool_call_id: ctx.tool_call_id,
            reply_to: reply_to(ctx.run)
          }

          %Trigger{}
          |> Trigger.self_scheduled_changeset(attrs, made_by)
          |> Repo.insert()
          |> case do
            {:ok, trigger} -> {:ok, describe(trigger)}
            {:error, changeset} -> created_meanwhile(ctx, changeset)
          end
        end
    end
  end

  @doc "The subagent's own schedules that are still to fire, oldest first."
  def list(account_id, subagent_id) do
    triggers =
      Repo.all(
        from t in Trigger,
          where:
            t.account_id == ^account_id and t.subagent_id == ^subagent_id and
              t.self_scheduled == true and t.enabled == true,
          order_by: t.id
      )

    {:ok, %{"now" => now_iso(), "schedules" => Enum.map(triggers, &describe/1)}}
  end

  @doc "Cancel one of the subagent's own schedules. It is deleted."
  def cancel(account_id, subagent_id, id) do
    with {:ok, id} <- schedule_id(id),
         %Trigger{} = trigger <-
           Repo.one(
             from t in Trigger,
               where:
                 t.id == ^id and t.account_id == ^account_id and t.subagent_id == ^subagent_id and
                   t.self_scheduled == true
           ) do
      {:ok, _} = Triggers.delete_trigger(trigger)
      {:ok, %{"cancelled" => id, "name" => trigger.name}}
    else
      {:error, _} = error -> error
      nil -> {:error, "no schedule #{id} of yours"}
    end
  end

  @doc """
  When `trigger` next fires, as a UTC `DateTime`, or nil (disabled, already
  fired, or an event trigger).
  """
  def next_fire(%Trigger{enabled: false}), do: nil
  def next_fire(%Trigger{kind: "once", last_fired_at: nil, fire_at: at}), do: at

  def next_fire(%Trigger{kind: "schedule", cron: cron, timezone: tz}) when is_binary(cron) do
    with {:ok, expr} <- Oban.Cron.Expression.parse(cron),
         %DateTime{} = local <- Oban.Cron.Expression.next_at(expr, local_now(tz)) do
      Zones.to_utc(DateTime.to_naive(local), tz)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def next_fire(_trigger), do: nil

  @doc "A schedule as the model sees it."
  def describe(%Trigger{} = t) do
    base = %{
      "id" => t.id,
      "name" => t.name,
      "message" => t.message,
      "conversation" => t.conversation_key,
      "next_fire_at" => iso(next_fire(t))
    }

    case t.kind do
      "once" -> Map.put(base, "at", iso(t.fire_at))
      _ -> Map.merge(base, %{"cron" => t.cron, "timezone" => t.timezone})
    end
  end

  # -- creating

  defp existing(%{run: %{id: run_id}, tool_call_id: call}) when is_binary(call) do
    Repo.one(from t in Trigger, where: t.created_by_run_id == ^run_id and t.tool_call_id == ^call)
  end

  defp existing(_ctx), do: nil

  # Lost a race with the same call's earlier attempt: theirs stands.
  defp created_meanwhile(ctx, changeset) do
    case existing(ctx) do
      %Trigger{} = trigger -> {:ok, describe(trigger)}
      nil -> {:error, errors(changeset)}
    end
  end

  defp message(%{"message" => m}) when is_binary(m) do
    case String.trim(m) do
      "" -> {:error, "message is empty: say what to do when it fires"}
      _ -> {:ok, m}
    end
  end

  defp message(_), do: {:error, "message is required: what to tell yourself when it fires"}

  defp label(%{"name" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> "follow-up"
      n -> String.slice(n, 0, 100)
    end
  end

  defp label(_), do: "follow-up"

  defp timing(args) do
    tz = Map.get(args, "timezone") || "Etc/UTC"

    cond do
      not Zones.known?(tz) ->
        {:error, "timezone #{inspect(tz)} is not an IANA time zone (like America/Toronto)"}

      count_given(args, ["at", "in_minutes", "cron"]) != 1 ->
        {:error, "give exactly one of at (a one-time date and time), in_minutes, or cron (recurring)"}

      Map.has_key?(args, "cron") ->
        recurring(args["cron"], tz)

      Map.has_key?(args, "in_minutes") ->
        in_minutes(args["in_minutes"])

      true ->
        at(args["at"], tz)
    end
  end

  defp count_given(args, keys), do: Enum.count(keys, &(Map.get(args, &1) not in [nil, ""]))

  defp in_minutes(n) when is_integer(n) and n >= 1 do
    once(DateTime.add(DateTime.utc_now(), n * 60, :second))
  end

  defp in_minutes(_), do: {:error, "in_minutes must be a whole number of minutes, 1 or more"}

  # An offset in the string wins; without one, it is wall-clock time in `tz`.
  defp at(at, tz) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, utc, _offset} ->
        once(utc)

      {:error, :missing_offset} ->
        case NaiveDateTime.from_iso8601(at) do
          {:ok, local} -> once(Zones.to_utc(local, tz))
          _ -> bad_at()
        end

      _ ->
        bad_at()
    end
  end

  defp at(_, _tz), do: bad_at()

  defp bad_at, do: {:error, ~s(at must be an ISO 8601 date and time, like "2026-12-18T09:00:00" or "2026-12-18T09:00:00-05:00")}

  defp once(%DateTime{} = utc) do
    now = DateTime.utc_now()
    max_days = limits()[:max_days_ahead]

    cond do
      DateTime.compare(utc, now) != :gt ->
        {:error, "at is in the past (it is now #{now_iso()})"}

      DateTime.diff(utc, now) > max_days * 86_400 ->
        {:error, "at is more than #{max_days} days away"}

      true ->
        {:ok, %{kind: "once", fire_at: %{utc | microsecond: {0, 6}}}}
    end
  end

  defp recurring(cron, tz) when is_binary(cron) do
    min = limits()[:min_interval_minutes]

    with {:ok, expr} <- parse_cron(cron),
         gap when is_integer(gap) <- min_gap(expr, tz) do
      if gap < min,
        do: {:error, "cron fires every #{gap} minutes at times; the shortest allowed gap is #{min} minutes"},
        else: {:ok, %{kind: "schedule", cron: cron, timezone: tz}}
    else
      :never -> {:ok, %{kind: "schedule", cron: cron, timezone: tz}}
      {:error, _} = error -> error
    end
  end

  defp recurring(_, _tz), do: {:error, "cron must be a five-field cron expression, like \"0 9 * * 1\""}

  defp parse_cron("@reboot"), do: {:error, "@reboot is not a schedule"}

  defp parse_cron(cron) do
    case Oban.Cron.Expression.parse(cron) do
      {:ok, expr} -> {:ok, expr}
      _ -> {:error, "cron #{inspect(cron)} is not a valid cron expression"}
    end
  rescue
    _ -> {:error, "cron #{inspect(cron)} is not a valid cron expression"}
  end

  # The shortest gap, in minutes, between consecutive firings over the next
  # month of wall-clock time; :never when it fires fewer than twice.
  defp min_gap(expr, tz) do
    start = local_now(tz)
    horizon = DateTime.add(start, @gap_horizon_days * 86_400, :second)

    start
    |> Stream.unfold(fn t ->
      case Oban.Cron.Expression.next_at(expr, t) do
        %DateTime{} = next -> if DateTime.compare(next, horizon) == :gt, do: nil, else: {next, next}
        _ -> nil
      end
    end)
    |> Stream.take(5_000)
    |> Stream.chunk_every(2, 1, :discard)
    |> Enum.reduce(:never, fn [a, b], acc ->
      gap = div(DateTime.diff(b, a), 60)
      if acc == :never or gap < acc, do: gap, else: acc
    end)
  end

  # Wall-clock now in `tz`, labelled UTC, as the cron matcher reads it.
  defp local_now(tz) do
    now = %{DateTime.utc_now() | second: 0, microsecond: {0, 0}}
    Zones.to_local(now, tz) |> DateTime.from_naive!("Etc/UTC")
  end

  defp check_active(agent_id) do
    max = limits()[:max_active]

    active =
      Repo.one(
        from t in Trigger,
          join: s in Norns.Subagents.Subagent,
          on: s.id == t.subagent_id,
          where: s.agent_id == ^agent_id and t.self_scheduled == true and t.enabled == true,
          select: count(t.id)
      )

    if active >= max,
      do: {:error, "this agent already has #{active} active schedules, the most allowed; cancel one first (list_schedules)"},
      else: :ok
  end

  # Where the run that makes a schedule answers, if it came in through a
  # connection (or is itself a follow-up of one).
  defp reply_to(%{origin: %{"connection_id" => _} = origin}), do: Map.take(origin, @reply_keys)
  defp reply_to(_run), do: nil

  defp schedule_id(id) when is_integer(id), do: {:ok, id}

  defp schedule_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> {:error, "schedule_id must be a schedule's id, from list_schedules"}
    end
  end

  defp schedule_id(_), do: {:error, "schedule_id must be a schedule's id, from list_schedules"}

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp now_iso, do: iso(DateTime.utc_now())
end
