defmodule Norns.Triggers do
  @moduledoc """
  Triggers: schedules and event subscriptions that start runs on subagents.

  Norns is the system of record for schedules. A minutely Oban job
  (`Norns.Workers.TriggerScheduler`) calls `fire_due/1`; each due schedule
  (its cron read in its own time zone) is claimed by an atomic
  `last_fired_at` update so it fires at most once per matching minute, then
  a run starts on the mapped subagent with `trigger_type: "schedule"`.

  A one-time trigger (kind `"once"`) fires at the first scheduler minute at
  or after its `fire_at`, then is disabled. A busy conversation does not
  lose it: it is tried again each minute, for up to a day.

  Events come from agents (the `publish` built-in), from Norns itself and from
  outside (`POST /api/v2/events`); all go through `Norns.Events.publish/4`, and
  every enabled event trigger in the account subscribed to that name (and
  whose filter the payload matches) starts a run with
  `trigger_type: "event"`. Norns does not know what an event means; a phone
  crossing into a new time zone, a deploy finishing and a door opening are
  all a name and a payload.

  A trigger whose subagent (or its Agent) is archived does not fire, from the
  scheduler, an event or by hand. It stays enabled, so restoring the subagent
  brings its schedules back.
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

  @doc """
  Create a trigger. `attrs` may carry `"post_to"`, `%{"connection" =>
  id_or_name, "chat" => chat_id}`: where the runs it starts post their
  answer (`post_to/3`).
  """
  def create_trigger(attrs) do
    %Trigger{}
    |> Trigger.changeset(attrs)
    |> put_post_to(attrs)
    |> Norns.Subagents.validate_subagent_in_account()
    |> Repo.insert()
  end

  @doc "Update a trigger; `\"post_to\" => nil` stops it posting."
  def update_trigger(%Trigger{} = trigger, attrs) do
    trigger
    |> Trigger.changeset(attrs)
    |> put_post_to(attrs)
    |> Norns.Subagents.validate_subagent_in_account()
    |> Repo.update()
  end

  @doc """
  The `reply_to` address for a trigger's `post_to`: a chat (its id, or a
  name such as "#eng" that has come in on the connection) on a connection
  the trigger's subagent may use, which is one kept to its Agent or one open
  to every Agent. The runs the trigger starts then post their answer there,
  the way a run started by a message answers in its chat
  (`Norns.Connections.Outbound`).
  """
  def post_to(account_id, subagent_id, %{"connection" => ref, "chat" => chat})
      when not is_nil(ref) and (is_binary(chat) or is_integer(chat)) and chat != "" do
    subagent = subagent_id && Repo.get_by(Norns.Subagents.Subagent, id: subagent_id, account_id: account_id)
    connection = Norns.Connections.get_connection(account_id, ref)

    cond do
      is_nil(subagent) ->
        {:error, "the trigger's subagent does not exist"}

      is_nil(connection) or connection.agent_id not in [nil, subagent.agent_id] ->
        {:error, "no connection #{inspect(ref)} this subagent may post on"}

      true ->
        {:ok,
         %{
           "connection_id" => connection.id,
           "connection" => connection.name,
           "source" => connection.connector,
           "address" => %{"chat" => chat_id(connection, to_string(chat))}
         }}
    end
  end

  def post_to(_account_id, _subagent_id, _post_to),
    do: {:error, "post_to needs a connection (id or name) and a chat"}

  # A chat named the way people see it ("#eng") is the id of the chat that
  # name last came in from on this connection; anything else is taken as an
  # id already.
  defp chat_id(connection, chat) do
    Repo.one(
      from(m in Norns.Connections.Message,
        where:
          m.connection_id == ^connection.id and m.direction == "in" and
            fragment("?->>'chat_name'", m.address) == ^chat,
        order_by: [desc: m.id],
        limit: 1,
        select: fragment("?->>'chat'", m.address)
      )
    ) || chat
  end

  defp fetch_post_to(attrs) do
    with :error <- Map.fetch(attrs, "post_to"), do: Map.fetch(attrs, :post_to)
  end

  defp put_post_to(changeset, attrs) do
    case fetch_post_to(attrs) do
      :error ->
        changeset

      {:ok, nil} ->
        Ecto.Changeset.put_change(changeset, :reply_to, nil)

      {:ok, post_to} ->
        subagent_id = Ecto.Changeset.get_field(changeset, :subagent_id)

        case post_to(Ecto.Changeset.get_field(changeset, :account_id), subagent_id, post_to) do
          {:ok, reply_to} -> Ecto.Changeset.put_change(changeset, :reply_to, reply_to)
          {:error, message} -> Ecto.Changeset.add_error(changeset, :post_to, message)
        end
    end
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
    {fired, skipped} = fire_due_schedules(minute)
    {once_fired, once_skipped} = fire_due_once(minute)
    {fired + once_fired, skipped + once_skipped}
  end

  defp fire_due_schedules(minute) do
    triggers = Repo.all(from(t in Trigger, where: t.enabled == true and t.kind == "schedule") |> live())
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

  @once_retry_window_s 24 * 60 * 60

  # One-time triggers due by `minute`. Claimed by setting `last_fired_at`
  # from nil, so only one scheduler fires each. A firing that fails (most
  # often a busy conversation) gives the claim back for the next minute,
  # until the retry window closes; a firing that succeeds disables it.
  defp fire_due_once(minute) do
    due =
      from(t in Trigger,
        where: t.enabled == true and t.kind == "once" and t.fire_at <= ^minute and is_nil(t.last_fired_at),
        order_by: t.fire_at
      )
      |> live()
      |> Repo.all()

    Enum.reduce(due, {0, 0}, fn trigger, {fired, skipped} ->
      with :claimed <- claim_once(trigger, minute),
           {:ok, _run_id} <- fire(trigger) do
        Repo.update_all(from(t in Trigger, where: t.id == ^trigger.id), set: [enabled: false, updated_at: DateTime.utc_now()])
        {fired + 1, skipped}
      else
        :already_fired ->
          {fired, skipped}

        {:error, reason} ->
          release_once(trigger, minute, reason)
          {fired, skipped + 1}
      end
    end)
  end

  defp claim_once(trigger, minute) do
    query = from t in Trigger, where: t.id == ^trigger.id and t.enabled == true and is_nil(t.last_fired_at)

    case Repo.update_all(query, set: [last_fired_at: minute, updated_at: DateTime.utc_now()]) do
      {1, _} -> :claimed
      {0, _} -> :already_fired
    end
  end

  defp release_once(trigger, minute, reason) do
    now = DateTime.utc_now()
    query = from(t in Trigger, where: t.id == ^trigger.id)

    if DateTime.diff(minute, trigger.fire_at) >= @once_retry_window_s do
      Logger.warning("One-time trigger #{trigger.id} (#{trigger.name}) gave up after a day: #{inspect(reason)}")
      Repo.update_all(query, set: [enabled: false, updated_at: now])
    else
      Repo.update_all(query, set: [last_fired_at: nil, updated_at: now])
    end
  end

  @doc """
  Fire a trigger immediately, outside its schedule. Does not touch
  `last_fired_at` — a manual test firing shouldn't eat the next scheduled one.
  Returns `{:ok, run_id}` or `{:error, reason}`.
  """
  def fire(%Trigger{} = trigger) do
    cond do
      not owned?(trigger) -> {:error, :not_found}
      not Repo.exists?(from(t in Trigger, where: t.id == ^trigger.id) |> live()) -> {:error, :subagent_archived}
      trigger.kind == "event" -> start_run(trigger, render_message(trigger, trigger.event, %{}))
      true -> start_run(trigger, trigger.message)
    end
  end

  # Whether the trigger's account owns its subagent. The changesets make
  # sure of it; a row written around them must still never fire.
  defp owned?(%Trigger{account_id: account_id, subagent_id: subagent_id}) do
    Repo.exists?(from s in Norns.Subagents.Subagent, where: s.id == ^subagent_id and s.account_id == ^account_id)
  end

  # Only triggers of a live subagent in a live Agent, of the trigger's own account.
  defp live(query) do
    from t in query,
      join: s in Norns.Subagents.Subagent,
      on: s.id == t.subagent_id and s.account_id == t.account_id,
      join: a in Norns.Agents.Agent,
      on: a.id == s.agent_id,
      where: is_nil(s.archived_at) and is_nil(a.archived_at)
  end

  @doc """
  Publish the event `name` with `payload` (a string-keyed map) from the API to
  `account_id`, reaching only the triggers of subagents in `agents` (an agent
  scope). Delegates to `Norns.Events.publish/4`: the event is logged, every
  enabled event trigger whose `event_filter` matches starts a run with its
  rendered message, and a trigger whose conversation is busy (or whose Agent or
  goal is paused) gets a delivery that waits and is retried.

  Returns `{:ok, %{event_id:, fired:, queued:, skipped:}}`, or
  `{:error, :invalid_event}` for a malformed name. No subscriber is not an error.
  """
  def fire_event(account_id, name, payload, agents \\ :all) do
    Norns.Events.publish(account_id, name, payload, source: "api", agents: agents)
  end

  @doc """
  The enabled, live event triggers in `account_id` (within `agents`, an
  agent scope) subscribed to `name` whose filter `payload` matches, with
  their subagent's `agent_id`: `[{trigger, agent_id}]`.
  """
  def subscribers(account_id, name, payload, agents \\ :all) do
    from(t in Trigger,
      where: t.account_id == ^account_id and t.kind == "event" and t.event == ^name and t.enabled == true,
      order_by: t.id
    )
    |> live()
    |> Norns.Agents.scope_by_subagent(agents)
    |> select([t, s], {t, s.agent_id})
    |> Repo.all()
    |> Enum.filter(fn {t, _} -> filter_matches?(t.event_filter, payload) end)
  end

  @doc """
  Start `trigger`'s run for the event `name` with `payload`. `{:ok, run_id}`,
  or `{:error, reason}`: `:busy`, `:agent_paused`, `:goal_paused` (try again
  later) or another reason. `Norns.Events` calls this for each delivery.
  """
  def deliver_event(%Trigger{} = trigger, name, payload) do
    case start_run(trigger, render_message(trigger, name, payload)) do
      {:ok, run_id} ->
        mark_fired(trigger)
        {:ok, run_id}

      {:error, reason} ->
        Logger.info("Event trigger #{trigger.id} (#{trigger.name}) did not fire: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc "Whether `trigger` can still take an event: enabled, and its subagent and Agent not archived."
  def live?(%Trigger{id: id}) do
    from(t in Trigger, where: t.id == ^id and t.enabled == true) |> live() |> Repo.exists?()
  end

  @doc "A short word for why a delivery did not start a run."
  def skip_word(reason), do: skip_reason(reason)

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

  # A subagent working on a goal (`Norns.Goals`): while the goal is paused
  # its scheduled runs wait, and an active goal with `fresh_runs` starts each
  # in a new conversation; the goal and its status note carry what the run
  # needs, and replies still go where the origin says.
  defp start_run(trigger, message) do
    message = with_style(trigger, message)
    type = if trigger.kind == "event", do: "event", else: "schedule"
    opts = [trigger_type: type, origin: origin(trigger, type)]

    case Norns.Goals.trigger_start(trigger.subagent_id) do
      :skip ->
        {:error, :goal_paused}

      {:fresh, goal_id} ->
        key = "goal-#{goal_id}-#{System.unique_integer([:positive])}"
        Registry.send_message(trigger.account_id, trigger.subagent_id, message, Keyword.put(opts, :conversation_key, key))

      :as_is ->
        opts =
          if trigger.conversation_key,
            do: Keyword.put(opts, :conversation_key, trigger.conversation_key),
            else: opts

        Registry.send_message(trigger.account_id, trigger.subagent_id, message, opts)
    end
  end

  # A run whose answer goes out on a connection where a chat message is the
  # wrong shape (an email, a text) is told so, as a message that came in
  # there is (`Norns.Connections.Router`). The note goes after the message,
  # so the run still opens with what the trigger says.
  defp with_style(%Trigger{reply_to: %{"connection_id" => id}} = trigger, message) when is_binary(message) do
    alias Norns.Connections.Catalog

    with %{} = connection <- Norns.Connections.get_connection(trigger.account_id, id),
         style when is_binary(style) <- Catalog.style(connection) do
      service = (Catalog.get(connection.connector) || %{})["title"] || connection.connector
      "#{message}\n\n[Your answer goes out by #{service} via #{connection.name}. #{style}]"
    else
      _ -> message
    end
  end

  defp with_style(_trigger, message), do: message

  # What the run records as having started it. A subagent's own follow-up
  # also names the run that scheduled it; a one-time one is that run's
  # request carrying on, so it is its cause (`run_id`, see `Norns.Runs.Story`),
  # where a recurring one is a standing job and is not. The connection
  # address it was made from goes along, so the reply goes back there
  # (`Norns.Connections.Outbound`). A trigger made through the API with
  # `post_to` carries its address the same way.
  defp origin(trigger, type) do
    base = %{"kind" => type, "trigger_id" => trigger.id}

    if trigger.self_scheduled do
      base
      |> Map.put("self_scheduled", true)
      |> Map.merge(trigger.reply_to || %{})
      |> then(fn o -> if trigger.created_by_run_id, do: Map.put(o, "scheduled_by_run_id", trigger.created_by_run_id), else: o end)
      |> then(fn o -> if trigger.kind == "once" and trigger.created_by_run_id, do: Map.put(o, "run_id", trigger.created_by_run_id), else: o end)
    else
      Map.merge(base, trigger.reply_to || %{})
    end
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
  defp skip_reason(:goal_paused), do: "goal_paused"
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
