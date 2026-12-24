defmodule Norns.Events do
  @moduledoc """
  The account's event bus: a log of named events, and their delivery to the
  event triggers subscribed to them (`Norns.Triggers`, kind `"event"`).

  Three kinds of publisher, one path:

    * the API: `POST /api/v2/events` (`source: "api"`), reaching the triggers
      in the key's agent scope
    * core itself (`source: "core"`): lifecycle events such as `goal.report`,
      open to every trigger in the account
    * an Agent, through the opt-in `publish` built-in (`source: "agent"`):
      the name is the Agent's slug, a dot, then the name the subagent gave
      (`steward.pr_waiting`). The Agent's own triggers get it; another
      Agent's trigger gets it only with a grant from the publisher (door
      `"events"`, `Norns.Agents.Grants`). The prefix is the owner: no Agent
      can publish under another's name or core's (`goal`, `run`, `agent`,
      `norns`).

  Every event is written to `events`, with one `event_deliveries` row per
  trigger it reaches. A delivery starts its run at once when it can; when the
  subscriber's conversation is busy, or its Agent or goal paused, it waits
  (`Norns.Events.DeliveryJob` tries again) instead of being dropped, for up
  to a day. Old events are pruned after #{30} days (`prune/1`).
  """

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Agents.Agent
  alias Norns.Events.{Delivery, DeliveryJob, Event}
  alias Norns.Triggers
  alias Norns.Triggers.Trigger

  @core_prefixes ~w(goal run agent norns)
  @short_name ~r/^[a-z0-9][a-z0-9_.:-]{0,79}$/
  @keep_days 30

  @doc "The PubSub topic the account's events page listens on."
  def topic(account_id), do: "events:#{account_id}"

  defp broadcast(account_id), do: Phoenix.PubSub.broadcast(Norns.PubSub, topic(account_id), :events_changed)

  @doc "Namespaces only core publishes in."
  def core_prefixes, do: @core_prefixes

  @doc """
  Publish the event `name` with `payload` in `account_id`.

  `opts`: `:source` (`"api"`, `"core"` or `"agent"`, default `"api"`),
  `:agents` (an agent scope for API events, default `:all`), `:agent` (the
  publishing `%Agent{}`, for `"agent"`), `:run_id` and `:tool_call_id` (the
  call that published it; the same call again finds its event and publishes
  nothing).

  `{:ok, %{event_id:, fired: [%{trigger_id:, run_id:}], queued:
  [%{trigger_id:, reason:}], skipped: [%{trigger_id:, reason:}]}}`.
  `queued` will be tried again; `skipped` will not. `{:error,
  :invalid_event}` for a malformed name or payload.
  """
  def publish(account_id, name, payload, opts \\ [])

  def publish(account_id, name, payload, opts) when is_map(payload) do
    source = Keyword.get(opts, :source, "api")

    cond do
      not Trigger.valid_event_name?(name) ->
        {:error, :invalid_event}

      existing = replayed(opts) ->
        {:ok, summary(existing) |> Map.put(:already_published, true)}

      true ->
        agent = Keyword.get(opts, :agent)

        {:ok, event} =
          %Event{
            account_id: account_id,
            name: name,
            payload: payload,
            source: source,
            agent_id: agent && agent.id,
            run_id: Keyword.get(opts, :run_id),
            tool_call_id: Keyword.get(opts, :tool_call_id)
          }
          |> Repo.insert()

        subscribers =
          account_id
          |> Triggers.subscribers(name, payload, if(source == "api", do: Keyword.get(opts, :agents, :all), else: :all))
          |> Enum.filter(fn {_t, agent_id} -> may_receive?(source, agent, agent_id) end)

        result =
          Enum.reduce(subscribers, %{event_id: event.id, fired: [], queued: [], skipped: []}, fn {trigger, _}, acc ->
            {:ok, delivery} = Repo.insert(%Delivery{event_id: event.id, trigger_id: trigger.id})

            case attempt(delivery, trigger, event) do
              {:delivered, run_id} -> %{acc | fired: acc.fired ++ [%{trigger_id: trigger.id, run_id: run_id}]}
              {:waiting, reason} -> %{acc | queued: acc.queued ++ [%{trigger_id: trigger.id, reason: reason}]}
              {:failed, reason} -> %{acc | skipped: acc.skipped ++ [%{trigger_id: trigger.id, reason: reason}]}
            end
          end)

        broadcast(account_id)
        {:ok, result}
    end
  end

  def publish(_account_id, _name, _payload, _opts), do: {:error, :invalid_event}

  @doc """
  The `publish` built-in: `args` `event` (a short name) and `payload` (an
  object). Published as `<agent slug>.<event>`, from `agent`, recorded with
  the run and call id.
  """
  def tool_publish(%Agent{} = agent, run_id, tool_call_id, args) when is_map(args) do
    short = args["event"]
    payload = args["payload"] || %{}

    cond do
      not (is_binary(short) and Regex.match?(@short_name, short)) ->
        {:error, "event must be a short name: lowercase letters, digits and _ . : -, 80 at most"}

      not is_map(payload) ->
        {:error, "payload must be an object"}

      agent.slug in @core_prefixes ->
        {:error, "an Agent named #{agent.slug} can't publish: that namespace is Norns's own"}

      true ->
        name = "#{agent.slug}.#{short}"

        case publish(agent.account_id, name, payload, source: "agent", agent: agent, run_id: run_id, tool_call_id: tool_call_id) do
          {:ok, r} ->
            {:ok,
             %{
               "event" => name,
               "delivered" => length(r.fired),
               "waiting" => length(r.queued),
               "not_delivered" => length(r.skipped)
             }
             |> then(&if r[:already_published], do: Map.put(&1, "already_published", true), else: &1)}

          {:error, :invalid_event} ->
            {:error, "#{name} is not a valid event name"}
        end
    end
  end

  @doc "Try a pending delivery again (`DeliveryJob`). `:ok`, `{:snooze, seconds}` or `:dropped`."
  def retry(delivery_id) do
    with %Delivery{status: "pending"} = delivery <- Repo.get(Delivery, delivery_id),
         %Event{} = event <- Repo.get(Event, delivery.event_id) do
      trigger = delivery.trigger_id && Repo.get(Trigger, delivery.trigger_id)

      cond do
        is_nil(trigger) or not Triggers.live?(trigger) ->
          drop(delivery, event, "trigger gone")

        # Who may receive it is asked again: a grant revoked or expired
        # while the delivery waited stops it.
        not still_receives?(event, trigger) ->
          drop(delivery, event, "not granted")

        DateTime.diff(DateTime.utc_now(), event.inserted_at) > 86_400 ->
          drop(delivery, event, "still waiting after a day")

        true ->
          result = attempt(delivery, trigger, event, enqueue: false)
          broadcast(event.account_id)

          case result do
            {:waiting, _} -> {:snooze, wait_seconds(delivery)}
            _ -> :ok
          end
      end
    else
      _ -> :ok
    end
  end

  @doc "The account's latest events, newest first, with deliveries (and their triggers) and Agent loaded."
  def list(account_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    from(e in Event, where: e.account_id == ^account_id, order_by: [desc: e.id], limit: ^limit)
    |> then(fn q -> if n = opts[:name], do: where(q, [e], e.name == ^n), else: q end)
    |> then(fn q -> if a = opts[:agent_id], do: where(q, [e], e.agent_id == ^a), else: q end)
    |> Repo.all()
    |> Repo.preload([:agent, deliveries: from(d in Delivery, order_by: d.id, preload: [trigger: :subagent])])
  end

  @doc "Delete events older than #{@keep_days} days. Returns how many."
  def prune(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@keep_days * 86_400)
    {n, _} = Repo.delete_all(from e in Event, where: e.inserted_at < ^cutoff)
    n
  end

  @doc "An event as JSON for the API and MCP."
  def describe(%Event{} = e) do
    %{
      "id" => e.id,
      "event" => e.name,
      "payload" => e.payload,
      "source" => e.source,
      "agent" => if(Ecto.assoc_loaded?(e.agent) and e.agent, do: e.agent.slug),
      "run_id" => e.run_id,
      "at" => e.inserted_at,
      "deliveries" =>
        if Ecto.assoc_loaded?(e.deliveries) do
          Enum.map(e.deliveries, fn d ->
            %{"trigger_id" => d.trigger_id, "status" => d.status, "run_id" => d.run_id, "attempts" => d.attempts, "error" => d.last_error}
          end)
        else
          []
        end
    }
  end

  # Who may receive what. API events reached the triggers in the key's scope
  # already; core's are the account's. An Agent's own triggers get its
  # events; another Agent's need the publisher's grant (door "events").
  defp may_receive?("agent", %Agent{id: id}, id), do: true
  defp may_receive?("agent", %Agent{} = publisher, agent_id), do: Norns.Agents.Grants.events_granted?(publisher.id, agent_id)
  defp may_receive?(_source, _agent, _agent_id), do: true

  defp still_receives?(%Event{} = event, %Trigger{} = trigger) do
    subscriber = Repo.one(from s in Norns.Subagents.Subagent, where: s.id == ^trigger.subagent_id, select: s.agent_id)
    publisher = event.agent_id && Repo.get(Agent, event.agent_id)

    trigger.account_id == event.account_id and
      (event.source != "agent" or (publisher != nil and may_receive?("agent", publisher, subscriber)))
  end

  defp attempt(delivery, trigger, event, opts \\ []) do
    case Triggers.deliver_event(trigger, event.name, event.payload) do
      {:ok, run_id} ->
        finish(delivery, "delivered", %{run_id: run_id, delivered_at: DateTime.utc_now()})
        {:delivered, run_id}

      {:error, reason} when reason in [:busy, :agent_paused, :goal_paused] ->
        word = Triggers.skip_word(reason)
        bump(delivery, word)
        if Keyword.get(opts, :enqueue, true), do: DeliveryJob.enqueue(delivery.id, wait_seconds(delivery))
        {:waiting, word}

      {:error, reason} ->
        word = Triggers.skip_word(reason)
        finish(delivery, "failed", %{last_error: word})
        {:failed, word}
    end
  end

  defp wait_seconds(%Delivery{last_error: "busy"}), do: 30
  defp wait_seconds(_), do: 300

  defp bump(delivery, word) do
    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id),
      inc: [attempts: 1],
      set: [last_error: word, updated_at: DateTime.utc_now()]
    )
  end

  # A dropped delivery is a change the events page shows, like any other.
  defp drop(delivery, event, reason) do
    finish(delivery, "dropped", %{last_error: reason})
    broadcast(event.account_id)
    :dropped
  end

  defp finish(delivery, status, fields) do
    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id),
      inc: [attempts: if(status in ["delivered", "failed"], do: 1, else: 0)],
      set: Keyword.merge([status: status, updated_at: DateTime.utc_now()], Map.to_list(fields))
    )
  end

  defp replayed(opts) do
    with run_id when not is_nil(run_id) <- opts[:run_id],
         call when is_binary(call) <- opts[:tool_call_id] do
      Repo.one(from e in Event, where: e.run_id == ^run_id and e.tool_call_id == ^call, preload: :deliveries)
    else
      _ -> nil
    end
  end

  defp summary(%Event{} = e) do
    by = Enum.group_by(e.deliveries, & &1.status)

    %{
      event_id: e.id,
      fired: Enum.map(by["delivered"] || [], &%{trigger_id: &1.trigger_id, run_id: &1.run_id}),
      queued: Enum.map(by["pending"] || [], &%{trigger_id: &1.trigger_id, reason: &1.last_error}),
      skipped: Enum.map((by["failed"] || []) ++ (by["dropped"] || []), &%{trigger_id: &1.trigger_id, reason: &1.last_error})
    }
  end
end
