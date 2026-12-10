defmodule NornsWeb.RunWebhookController do
  use NornsWeb, :controller

  alias Norns.Runs.RunWebhooks

  def index(conn, _params) do
    account = conn.assigns.current_account
    data = account.id |> RunWebhooks.list_run_webhooks(NornsWeb.AgentScope.agents(conn)) |> Enum.map(&NornsWeb.JSON.run_webhook/1)
    json(conn, %{data: data})
  end

  # The secret appears in this response and nowhere else afterwards.
  def create(conn, params) do
    account = conn.assigns.current_account

    with {:ok, agent_id} <- webhook_agent(conn, params) do
      attrs =
        params
        |> Map.drop(["secret", "agent"])
        |> Map.merge(%{"account_id" => account.id, "agent_id" => agent_id})

      case RunWebhooks.create_run_webhook(attrs) do
        {:ok, webhook} ->
          conn
          |> put_status(201)
          |> json(%{data: NornsWeb.JSON.run_webhook(webhook, secret: true)})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    else
      {:error, message} -> conn |> put_status(422) |> json(%{error: %{agent: [message]}})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, webhook} <- fetch(conn, id) do
      json(conn, %{data: NornsWeb.JSON.run_webhook(webhook)})
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, webhook} <- fetch(conn, id) do
      attrs = Map.drop(params, ["id", "account_id", "secret", "agent_id", "agent"])

      case RunWebhooks.update_run_webhook(webhook, attrs) do
        {:ok, webhook} ->
          json(conn, %{data: NornsWeb.JSON.run_webhook(webhook)})

        {:error, changeset} ->
          conn |> put_status(422) |> json(%{error: format_errors(changeset)})
      end
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, webhook} <- fetch(conn, id) do
      {:ok, _} = RunWebhooks.delete_run_webhook(webhook)
      send_resp(conn, 204, "")
    end
  end

  # Deliver a sample event now, synchronously, and report what the receiver
  # answered. For checking a deployment end to end.
  def test(conn, %{"run_webhook_id" => id}) do
    with {:ok, webhook} <- fetch(conn, id) do
      case RunWebhooks.deliver(webhook, "run.test", RunWebhooks.test_body()) do
        :ok ->
          json(conn, %{data: %{status: "delivered"}})

        {:error, {:status, status}} ->
          conn
          |> put_status(502)
          |> json(%{data: %{status: "rejected", http_status: status}})

        {:error, exception} ->
          conn
          |> put_status(502)
          |> json(%{data: %{status: "unreachable", error: Exception.message(exception)}})
      end
    end
  end

  # A key over all agents may leave the agent out: the webhook then hears
  # every agent. A narrower key's webhook is always one of its agents.
  defp webhook_agent(conn, params) do
    named? = Map.get(params, "agent") not in [nil, ""] or Map.get(params, "agent_id") not in [nil, ""]

    if NornsWeb.AgentScope.agents(conn) == :all and not named? do
      {:ok, nil}
    else
      with {:ok, agent} <- NornsWeb.AgentScope.agent_for_create(conn, params), do: {:ok, agent.id}
    end
  end

  defp fetch(conn, id) do
    case RunWebhooks.get_run_webhook(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn)) do
      nil -> {:error, :not_found}
      webhook -> {:ok, webhook}
    end
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  def action(conn, _) do
    case apply(__MODULE__, action_name(conn), [conn, conn.params]) do
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
      conn -> conn
    end
  end
end
