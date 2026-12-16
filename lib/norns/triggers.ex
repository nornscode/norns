defmodule Norns.Triggers do
  @moduledoc """
  Triggers: schedules and event subscriptions that start runs on subagents.

  Norns is the system of record for schedules. A minutely Oban job
  (`Norns.Workers.TriggerScheduler`) calls `fire_due/1`; each due schedule
  (its cron read in its own time zone) is claimed by an atomic
  `last_fired_at` update so it fires at most once per matching minute, then
  a run starts on the mapped subagent with `trigger_type: "schedule"`.

  Events come from outside: `POST /api/v2/events` calls `fire_event/3`, and
  every enabled event trigger in the account subscribed to that name (and
  whose filter the payload matches) starts a run with
  `trigger_type: "event"`. Norns does not know what an event means; a phone
  crossing into a new time zone, a deploy finishing and a door opening are
  all a name and a payload.
  """

  import Ecto.Query

  require Logger

  alias Norns.Repo
  alias Norns.Triggers.{Trigger, Zones}
  alias Norns.Subagents.Registry

  @placeholder ~r/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/

  @doc "The account's triggers, optionally of one subagent, within an agent scope (`Norns.Agents`)."
  def list_triggers(account_id, subagent_id \\ nil, agents \\ :all) do
    from(t in Trigger, where: t.account_id == ^account_id, order_by: t.id)
    |> then(fn q -> if subagent_id, do: where(q, [t], t.subagent_id == ^subagent_id), else: q end)
    |> Norns.Agents.scope_by_subagent(agents)
    |> Repo.all()
  end

  def get_trigger(account_id, id, agents \\ :all) do
    from(t in Trigger, where: t.account_id == ^account_id and t.id == ^id)
    |> Norns.Agents.scope_by_subagent(agents)
    |> Repo.one()
  end

  def create_trigger(attrs) do
    %Trigger{}
    |> Trigger.changeset(attrs)
    |> Norns.Subagents.validate_subagent_in_account()
    |> Repo.insert()
  end

  def update_trigger(%Trigger{} = trigger, attrs) do
    trigger
    |> Trigger.changeset(attrs)
    |> Norns.Subagents.validate_subagent_in_account()
    |> Repo.update()
  end

  def delete_trigger(%Trigger{} = trigger) do
    Repo.delete(trigger)
  end

  @doc """
  Fire every enabled schedule whose cron matches `minute` (a UTC datetime,
  truncated to the minute by the caller) on the clock of its own time zone.

  Firing is claim-then-run: `last_fired_at` is advanced with a conditional
  update before the run starts, so a retried or concurrently-running
  scheduler cannot double-fire. Returns `{fired, skipped}` counts.
  """
  def fire_due(minute) do
    triggers = Repo.all(from t in Trigger, where: t.enabled == true and t.kind == "schedule")
    local = Zones.local_times(Enum.map(triggers, & &1.timezone), minute)

    Enum.reduce(triggers, {0, 0}, fn trigger, {fired, skipped} ->
      with {:ok, expr} <- parse_cron(trigger),
           true <- Oban.Cron.Expression.now?(expr, Map.get(local, trigger.timezone, minute)),
           :claimed <- claim(trigger, minute),
           {:ok, _run_id} <- fire(trigger) do
        {fired + 1, skipped}
      else
        false -> {fired, skipped}
        :already_fired -> {fired, skipped}
        # A paused Agent's schedules don't fire; resume replays nothing.
        {:error, :agent_paused} -> {fired, skipped + 1}
        {:error, reason} ->
          Logger.warning("Trigger #{trigger.id} (#{trigger.name}) did not fire: #{inspect(reason)}")
          {fired, skipped + 1}
      end
    end)
  end

  @doc """
  Fire a trigger immediately, outside its schedule. Does not touch
  `last_fired_at` — a manual test firing shouldn't eat the next scheduled one.
  Returns `{:ok, run_id}` or `{:error, reason}`.
  """
  def fire(%Trigger{kind: "event"} = trigger), do: start_run(trigger, render_message(trigger, trigger.event, %{}))
  def fire(%Trigger{} = trigger), do: start_run(trigger, trigger.message)

  @doc """
  Deliver the event `name` with `payload` (a string-keyed map) to `account_id`
  (only to the triggers of subagents in `agents`, an agent scope):
  every enabled event trigger subscribed to `name` whose `event_filter`
  matches the payload starts a run with the trigger's message, rendered
  against the payload.

  Returns `{:ok, %{fired: [%{trigger_id:, run_id:}], skipped: [%{trigger_id:,
  reason:}]}}`, or `{:error, :invalid_event}` for a malformed name. A trigger
  whose conversation is busy is skipped with reason `"busy"`, as a schedule
  is: an event is not a person, and must not land as the answer to an open
  question. No subscriber is not an error.
  """
  def fire_event(account_id, name, payload, agents \\ :all)

  def fire_event(account_id, name, payload, agents) when is_map(payload) do
    if Trigger.valid_event_name?(name) do
      triggers =
        from(t in Trigger,
          where: t.account_id == ^account_id and t.kind == "event" and t.event == ^name and t.enabled == true,
          order_by: t.id
        )
        |> Norns.Agents.scope_by_subagent(agents)
        |> Repo.all()

      result =
        triggers
        |> Enum.filter(&filter_matches?(&1.event_filter, payload))
        |> Enum.reduce(%{fired: [], skipped: []}, fn trigger, acc ->
          case start_run(trigger, render_message(trigger, name, payload)) do
            {:ok, run_id} ->
              mark_fired(trigger)
              %{acc | fired: acc.fired ++ [%{trigger_id: trigger.id, run_id: run_id}]}

            {:error, reason} ->
              Logger.warning("Event trigger #{trigger.id} (#{trigger.name}) did not fire: #{inspect(reason)}")
              %{acc | skipped: acc.skipped ++ [%{trigger_id: trigger.id, reason: skip_reason(reason)}]}
          end
        end)

      {:ok, result}
    else
      {:error, :invalid_event}
    end
  end

  def fire_event(_account_id, _name, _payload, _agents), do: {:error, :invalid_event}

  @doc """
  The message an event trigger starts its run with: `{{dot.path}}` replaced
  by that payload value (empty when absent; maps and lists as JSON). A
  message that names no path gets the event appended instead, so the subagent
  is never told something happened without being told what.
  """
  def render_message(%Trigger{message: message}, name, payload) do
    if Regex.match?(@placeholder, message) do
      Regex.replace(@placeholder, message, fn _, path -> payload_text(payload, path) end)
    else
      body = if payload == %{}, do: "", else: "\n" <> Jason.encode!(payload, pretty: true)
      message <> "\n\nEvent: " <> name <> body
    end
  end

  defp start_run(trigger, message) do
    type = if trigger.kind == "event", do: "event", else: "schedule"
    opts = [trigger_type: type, origin: %{"kind" => type, "trigger_id" => trigger.id}]

    opts =
      if trigger.conversation_key,
        do: Keyword.put(opts, :conversation_key, trigger.conversation_key),
        else: opts

    Registry.send_message(trigger.account_id, trigger.subagent_id, message, opts)
  end

  defp filter_matches?(filter, payload) when is_map(filter) do
    Enum.all?(filter, fn {key, value} -> Map.fetch(payload, key) == {:ok, value} end)
  end

  defp filter_matches?(_, _), do: true

  defp payload_text(payload, path) do
    value =
      try do
        get_in(payload, String.split(path, "."))
      rescue
        _ -> nil
      end

    case value do
      nil -> ""
      v when is_binary(v) -> v
      v when is_map(v) or is_list(v) -> Jason.encode!(v)
      v -> to_string(v)
    end
  end

  defp skip_reason(:busy), do: "busy"
  defp skip_reason(:agent_paused), do: "paused"
  defp skip_reason(reason), do: inspect(reason)

  defp mark_fired(trigger) do
    now = DateTime.utc_now()
    Repo.update_all(from(t in Trigger, where: t.id == ^trigger.id), set: [last_fired_at: now, updated_at: now])
  end

  defp parse_cron(trigger) do
    case Oban.Cron.Expression.parse(trigger.cron) do
      {:ok, expr} -> {:ok, expr}
      {:error, _} -> {:error, :invalid_cron}
    end
  end

  # Atomic claim: only one scheduler run wins a given minute. `last_fired_at`
  # strictly before the minute (or never) is claimable; anything else means a
  # concurrent or earlier scheduler already fired this minute.
  defp claim(trigger, minute) do
    query =
      from t in Trigger,
        where:
          t.id == ^trigger.id and t.enabled == true and
            (is_nil(t.last_fired_at) or t.last_fired_at < ^minute)

    case Repo.update_all(query, set: [last_fired_at: minute, updated_at: DateTime.utc_now()]) do
      {1, _} -> :claimed
      {0, _} -> :already_fired
    end
  end
end
