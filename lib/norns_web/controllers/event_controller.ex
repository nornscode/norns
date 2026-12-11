defmodule NornsWeb.EventController do
  @moduledoc """
  `POST /api/v2/events`: deliver an event to the account's event triggers.

  Body: `{"event": "<name>", "payload": {...}}`. `payload` is optional and
  must be a JSON object. Answers 202 with which triggers started a run and
  which were skipped (a busy conversation, most often); an event nobody
  subscribed to is accepted with both lists empty. 422 for a malformed name
  or payload.
  """

  use NornsWeb, :controller

  alias Norns.Triggers

  def create(conn, params) do
    account = conn.assigns.current_account
    name = Map.get(params, "event")
    payload = Map.get(params, "payload", %{})

    if is_map(payload) do
      case Triggers.fire_event(account.id, name, payload, NornsWeb.AgentScope.agents(conn)) do
        {:ok, %{fired: fired, skipped: skipped}} ->
          conn
          |> put_status(202)
          |> json(%{status: "accepted", event: name, fired: fired, skipped: skipped})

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
