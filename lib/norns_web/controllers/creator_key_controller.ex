defmodule NornsWeb.CreatorKeyController do
  @moduledoc """
  Creator keys an app makes for its users (`mints_creator_keys` on the
  app's key). Each user gets a key of their own over the Agents it creates,
  so Norns, not the app, keeps one user's Agents from another's. The app
  sees, replaces and revokes only the keys it made.

  Replacing a key (`rotate`) keeps its Agents; revoking one leaves them to
  the account's admin keys.
  """

  use NornsWeb, :controller

  alias Norns.Accounts
  alias Norns.Accounts.ApiKey

  plug :require_minter

  def index(conn, _params) do
    json(conn, %{data: Enum.map(Accounts.list_minted_keys(conn.assigns.api_key), &NornsWeb.JSON.api_key/1)})
  end

  def create(conn, %{"name" => name}) when is_binary(name) do
    case Accounts.mint_creator_key(conn.assigns.api_key, name) do
      {:ok, key} ->
        conn |> put_status(201) |> json(%{data: key |> NornsWeb.JSON.api_key() |> Map.put(:token, key.token)})

      {:error, %Ecto.Changeset{} = changeset} ->
        conn |> put_status(422) |> json(%{error: Ecto.Changeset.traverse_errors(changeset, fn {msg, _} -> msg end)})
    end
  end

  def create(conn, _params), do: conn |> put_status(422) |> json(%{error: %{name: ["can't be blank"]}})

  def rotate(conn, %{"name" => name}) do
    with %ApiKey{} <- Accounts.get_minted_key(conn.assigns.api_key, name),
         {:ok, key} <- Accounts.rotate_api_key(conn.assigns.current_account.id, name) do
      json(conn, %{data: key |> NornsWeb.JSON.api_key() |> Map.put(:token, key.token)})
    else
      _ -> not_found(conn)
    end
  end

  def delete(conn, %{"name" => name}) do
    with %ApiKey{} <- Accounts.get_minted_key(conn.assigns.api_key, name),
         :ok <- Accounts.revoke_api_key(conn.assigns.current_account.id, name) do
      send_resp(conn, 204, "")
    else
      _ -> not_found(conn)
    end
  end

  defp not_found(conn), do: conn |> put_status(404) |> json(%{error: "not found"})

  defp require_minter(conn, _opts) do
    if ApiKey.mints_creator_keys?(conn.assigns[:api_key]) do
      conn
    else
      conn
      |> put_status(403)
      |> json(%{error: "forbidden", reason: "this key can't make creator keys; give it mints_creator_keys"})
      |> halt()
    end
  end
end
