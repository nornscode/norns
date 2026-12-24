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

  def create(conn, %{"name" => name} = params) when is_binary(name) do
    case Accounts.mint_creator_key(conn.assigns.api_key, name, params["spend_caps"]) do
      {:ok, key} ->
        conn |> put_status(201) |> json(%{data: key |> NornsWeb.JSON.api_key() |> Map.put(:token, key.token)})

      error ->
        refused(conn, error)
    end
  end

  def create(conn, _params), do: conn |> put_status(422) |> json(%{error: %{name: ["can't be blank"]}})

  @doc "A key it made, with what its Agents have spent this hour and today against its caps."
  def show(conn, %{"name" => name}) do
    case Accounts.get_minted_key(conn.assigns.api_key, name) do
      %ApiKey{} = key -> json(conn, %{data: with_spend(key, conn.assigns.current_account.id)})
      nil -> not_found(conn)
    end
  end

  @doc "Change a key's spend caps: `spend_caps: {hourly_usd, daily_usd}`, null removes one."
  def update(conn, %{"name" => name, "spend_caps" => caps}) when is_map(caps) do
    with %ApiKey{} = key <- Accounts.get_minted_key(conn.assigns.api_key, name),
         {:ok, key} <- Accounts.set_minted_key_caps(conn.assigns.api_key, key, caps) do
      json(conn, %{data: with_spend(key, conn.assigns.current_account.id)})
    else
      nil -> not_found(conn)
      error -> refused(conn, error)
    end
  end

  def update(conn, _params), do: conn |> put_status(422) |> json(%{error: %{spend_caps: ["is required"]}})

  defp with_spend(key, account_id) do
    spend =
      key
      |> Norns.Agents.Control.key_usage(account_id, all: true)
      |> Map.new(fn u -> {u.window, %{spent_usd: Decimal.to_string(Decimal.round(u.spent, 4), :normal), resets_at: u.resets_at}} end)

    key |> NornsWeb.JSON.api_key() |> Map.put(:spend, spend)
  end

  defp refused(conn, {:error, %Ecto.Changeset{} = changeset}),
    do: conn |> put_status(422) |> json(%{error: Ecto.Changeset.traverse_errors(changeset, fn {msg, _} -> msg end)})

  defp refused(conn, {:error, :too_many_keys}),
    do: conn |> put_status(422) |> json(%{error: %{name: ["this key has made as many keys as it may (max_minted_keys)"]}})

  defp refused(conn, {:error, :over_ceiling}),
    do: conn |> put_status(422) |> json(%{error: %{spend_caps: ["daily_usd must be a number no higher than this key's minted_daily_cap_usd"]}})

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
