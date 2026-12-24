defmodule Norns.Triggers.Trigger do
  @moduledoc """
  Something that starts a run on a subagent without a person sending a message:
  a schedule, or an event.

  Triggers are Norns data, not worker config — a composed subagent has no repo
  for a schedule to live in (see `docs/plan-subagent-builder.md`). `message` is
  the content the run starts with, as if a user had sent it.

  ## Kinds

    * `"schedule"` (the default) — `cron` is a standard five-field
      expression (or an `@daily`-style alias), validated with
      `Oban.Cron.Expression`, and read as wall-clock time in `timezone`, an
      IANA zone name (default `"Etc/UTC"`). `"30 7 * * *"` in
      `"America/Toronto"` fires at 7:30 in Toronto in winter and in summer;
      moving the trigger to another zone is one update of `timezone`. As
      with any cron, a local time skipped by a clock change does not fire
      that day, and one repeated fires in each of its two hours.

    * `"event"` — fires when something POSTs an event named `event` to
      `/api/v2/events` (see `Norns.Triggers.fire_event/3`). `event_filter`
      narrows it: every key must equal the same top-level key of the event's
      payload (`%{"place" => "gym"}` fires only for the gym). The message
      may name payload values as `{{dot.path}}`; a message that names none
      has the event and its payload appended, so the subagent always sees what
      happened. `cron` is unused.

    * `"once"` — fires once, at `fire_at` (the first scheduler minute at or
      after it), and is then disabled. If its conversation is busy then, it
      tries again each minute for a day before giving up.

  ## Made by a subagent

  `self_scheduled` marks a trigger a subagent made for itself with the
  `schedule` built-in (`Norns.Schedules`), rather than one a person or an
  app made through the API. `created_by_run_id` is the run that made it, and
  `reply_to` the connection address that run answered, so the follow-up
  answers there too. Such names need not be unique.

  A trigger made through the API sets `reply_to` with `post_to` (a
  connection and a chat, `Norns.Triggers.post_to/3`), so a scheduled
  report lands in a Slack channel or a Telegram chat.

  `conversation_key` is optional: unset, every firing starts a fresh
  conversation (task mode); set, firings share persistent history under that
  key. `last_fired_at` is the schedule's dedupe claim — a schedule fires at
  most once per matching minute, no matter how many schedulers observe it —
  and records the last firing of an event trigger.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(schedule event once)
  @event_name ~r/^[a-z0-9][a-z0-9_.:-]{0,99}$/

  schema "triggers" do
    field :name, :string
    field :kind, :string, default: "schedule"
    field :cron, :string
    field :timezone, :string, default: "Etc/UTC"
    field :event, :string
    field :event_filter, :map, default: %{}
    field :message, :string
    field :conversation_key, :string
    field :enabled, :boolean, default: true
    field :last_fired_at, :utc_datetime_usec
    field :fire_at, :utc_datetime_usec
    field :self_scheduled, :boolean, default: false
    field :tool_call_id, :string
    field :reply_to, :map

    belongs_to :created_by_run, Norns.Runs.Run

    belongs_to :account, Norns.Accounts.Account
    belongs_to :subagent, Norns.Subagents.Subagent

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds

  @doc "Whether `name` is a well-formed event name: lowercase, `a-z0-9_.:-`, 100 at most."
  def valid_event_name?(name) when is_binary(name), do: Regex.match?(@event_name, name)
  def valid_event_name?(_), do: false

  def changeset(trigger, attrs) do
    trigger
    |> cast(attrs, [
      :account_id,
      :subagent_id,
      :name,
      :kind,
      :cron,
      :timezone,
      :event,
      :event_filter,
      :message,
      :conversation_key,
      :enabled,
      :fire_at
    ])
    |> validate_required([:account_id, :subagent_id, :name, :message])
    |> validate_inclusion(:kind, @kinds)
    |> validate_kind()
    |> validate_timezone()
    |> unique_constraint([:account_id, :name])
    |> foreign_key_constraint(:subagent_id)
    |> foreign_key_constraint(:subagent_id, name: :triggers_subagent_account_fkey, message: "does not exist")
  end

  @doc """
  A trigger a subagent makes for itself: `changeset/2` plus who made it.
  `attrs` here come from core, never from an API caller.
  """
  def self_scheduled_changeset(trigger, attrs, made_by) do
    trigger
    |> changeset(attrs)
    |> put_change(:self_scheduled, true)
    |> put_change(:created_by_run_id, made_by[:run_id])
    |> put_change(:tool_call_id, made_by[:tool_call_id])
    |> put_change(:reply_to, made_by[:reply_to])
    |> unique_constraint([:created_by_run_id, :tool_call_id],
      name: :triggers_created_by_run_id_tool_call_id_index
    )
  end

  defp validate_kind(changeset) do
    case get_field(changeset, :kind) do
      "event" ->
        changeset
        |> validate_required([:event])
        |> validate_format(:event, @event_name,
          message: "is lowercase letters, digits and _ . : -, 100 at most"
        )
        |> validate_filter()

      "once" ->
        validate_required(changeset, [:fire_at])

      _ ->
        changeset
        |> validate_required([:cron])
        |> validate_cron()
    end
  end

  defp validate_filter(changeset) do
    validate_change(changeset, :event_filter, fn :event_filter, filter ->
      if Enum.all?(filter, fn {_k, v} -> is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v) end),
        do: [],
        else: [event_filter: "values must be strings, numbers, booleans or null"]
    end)
  end

  defp validate_cron(changeset) do
    validate_change(changeset, :cron, fn :cron, cron ->
      case Oban.Cron.Expression.parse(cron) do
        {:ok, _} -> []
        {:error, %{message: message}} -> [cron: message]
        {:error, _} -> [cron: "is not a valid cron expression"]
      end
    end)
  rescue
    _ -> add_error(changeset, :cron, "is not a valid cron expression")
  end

  # Postgres holds the IANA database, so Norns needs no copy of its own: a
  # zone is valid if the database knows its name.
  defp validate_timezone(changeset) do
    validate_change(changeset, :timezone, fn :timezone, tz ->
      if Norns.Triggers.Zones.known?(tz),
        do: [],
        else: [timezone: "is not an IANA time zone (like America/Toronto)"]
    end)
  end
end
