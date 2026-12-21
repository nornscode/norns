defmodule NornsWeb.EventController do
  @moduledoc """
  `POST /api/v2/events`: deliver an event to the account's event triggers.

  Body: `{"event": "<name>", "payload": {...}}`. `payload` is optional and
  must be a JSON object. Answers 202 with the event's id, which triggers
  started a run, which are queued (a busy conversation or a paused Agent:
  they get it once free) and which were skipped; an event nobody subscribed
  to is accepted with the lists empty. 422 for a malformed name or payload.

  `GET /api/v2/events`: the latest events in the key's scope, newest first,
  with their deliveries (`?event=<name>`, `?limit=`, at most 200).
  """

  use NornsWeb, :controller

  alias Norns.Triggers

  def index(conn, params) do
    account = conn.assigns.current_account
    limit = params |> Map.get("limit", "50") |> to_string() |> Integer.parse() |> case do
      {n, _} -> n |> max(1) |> min(200)
      _ -> 50
    end

    events =
      account.id
      |> Norns.Events.list(limit: limit, name: params["event"])
      |> Enum.filter(&visible?(&1, NornsWeb.AgentScope.agents(conn)))

    json(conn, %{data: Enum.map(events, &Norns.Events.describe/1)})
  end

  # A key scoped to some Agents sees the events they published and the
  # deliveries to their triggers; an account key sees everything.
  defp visible?(_event, :all), do: true

  defp visible?(event, agents) do
    ids = Enum.map(agents, &if(is_map(&1), do: &1.id, else: &1))

    event.agent_id in ids or
      Enum.any?(event.deliveries, fn d -> d.trigger && d.trigger.subagent && d.trigger.subagent.agent_id in ids end)
  end

  def create(conn, params) do
    account = conn.assigns.current_account
    name = Map.get(params, "event")
    payload = Map.get(params, "payload", %{})

    if is_map(payload) do
      case Triggers.fire_event(account.id, name, payload, NornsWeb.AgentScope.agents(conn)) do
        {:ok, %{event_id: id, fired: fired, queued: queued, skipped: skipped}} ->
          conn
          |> put_status(202)
          |> json(%{status: "accepted", event: name, event_id: id, fired: fired, queued: queued, skipped: skipped})

        {:error, :invalid_event} ->
          conn
          |> put_status(422)
          |> json(%{error: %{event: ["is required: lowercase letters, digits and _ . : -, 100 at most"]}})
      end
    else
      conn |> put_status(422) |> json(%{error: %{payload: ["must be a JSON object"]}})
    end
  end
end
