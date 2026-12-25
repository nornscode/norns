defmodule NornsWeb.TriggerController do
  use NornsWeb, :controller

  alias Norns.Triggers

  def index(conn, params) do
    account = conn.assigns.current_account

    triggers =
      case Map.get(params, "subagent_id") do
        nil -> Triggers.list_triggers(account.id, nil, NornsWeb.AgentScope.agents(conn))
        subagent_id -> Triggers.list_triggers(account.id, subagent_id, NornsWeb.AgentScope.agents(conn))
      end

    json(conn, %{data: Enum.map(triggers, &NornsWeb.JSON.trigger/1)})
  end

  def create(conn, params) do
    account = conn.assigns.current_account
    attrs = Map.put(params, "account_id", account.id)

    if NornsWeb.AgentScope.subagent_allowed?(conn, params["subagent_id"]) do
      case Triggers.create_trigger(attrs) do
        {:ok, trigger} ->
          conn |> put_status(201) |> json(%{data: NornsWeb.JSON.trigger(trigger)})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      conn |> put_status(422) |> json(%{error: %{subagent_id: ["does not exist"]}})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, trigger} <- fetch_trigger(conn, id) do
      json(conn, %{data: NornsWeb.JSON.trigger(trigger)})
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, trigger} <- fetch_trigger(conn, id) do
      attrs = Map.drop(params, ["id", "account_id", "subagent_id", "last_fired_at"])

      case Triggers.update_trigger(trigger, attrs) do
        {:ok, trigger} ->
          json(conn, %{data: NornsWeb.JSON.trigger(trigger)})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, trigger} <- fetch_trigger(conn, id) do
      {:ok, _} = Triggers.delete_trigger(trigger)
      send_resp(conn, 204, "")
    end
  end

  # Fire outside the schedule — the builder loop's "test it now" without
  # waiting for Friday. Doesn't consume the next scheduled firing.
  def fire(conn, %{"trigger_id" => id}) do
    with {:ok, trigger} <- fetch_trigger(conn, id) do
      case Triggers.fire(trigger) do
        {:ok, run_id} -> conn |> put_status(202) |> json(%{status: "accepted", run_id: run_id})
        {:error, :busy} -> conn |> put_status(409) |> json(%{error: "agent is busy"})
        {:error, :indeterminate} -> conn |> put_status(503) |> json(%{error: "indeterminate", message: "the process stopped while taking the message; it may have been accepted. Check the conversation's runs before sending again"})
        {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
        {:error, reason} -> conn |> put_status(500) |> json(%{error: inspect(reason)})
      end
    end
  end

  defp fetch_trigger(conn, id) do
    case Triggers.get_trigger(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn)) do
      nil -> {:error, :not_found}
      trigger -> {:ok, trigger}
    end
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  # Override action/2 to handle {:error, :not_found} from with clauses
  def action(conn, _) do
    args = [conn, conn.params]

    case apply(__MODULE__, action_name(conn), args) do
      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "not found"})

      conn ->
        conn
    end
  end
end
