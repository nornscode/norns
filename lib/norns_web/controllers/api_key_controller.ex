defmodule NornsWeb.ApiKeyController do
  use NornsWeb, :controller

  alias Norns.Accounts

  # Only a key over all agents reaches this controller: the Auth plug turns
  # worker keys away from every REST route, and RequireAllAgents turns away
  # keys over some agents, so no narrower key can mint a wider one.
  #
  # Scopes: %{"kind" => "api", "agents" => "all" | [id or slug, ...]} or
  # %{"kind" => "worker", "gard_id" => id, "capabilities" => [...]}.

  def index(conn, _params) do
    account = conn.assigns.current_account
    json(conn, %{data: Enum.map(Accounts.list_api_keys(account.id), &NornsWeb.JSON.api_key/1)})
  end

  def create(conn, params) do
    account = conn.assigns.current_account

    case Accounts.create_api_key(account.id, Map.take(params, ["name", "scope"])) do
      {:ok, key} ->
        # The token is returned exactly once, here. List never includes it.
        data = key |> NornsWeb.JSON.api_key() |> Map.put(:token, key.token)
        conn |> put_status(201) |> json(%{data: data})

      {:error, changeset} ->
        conn |> put_status(422) |> json(%{error: format_errors(changeset)})
    end
  end

  def delete(conn, %{"name" => name}) do
    account = conn.assigns.current_account

    case Accounts.revoke_api_key(account.id, name) do
      :ok -> send_resp(conn, 204, "")
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
    end
  end

  # A new token for the same key: its Agents stay. Shown once.
  def rotate(conn, %{"name" => name}) do
    case Accounts.rotate_api_key(conn.assigns.current_account.id, name) do
      {:ok, key} -> json(conn, %{data: key |> NornsWeb.JSON.api_key() |> Map.put(:token, key.token)})
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
    end
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
