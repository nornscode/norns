defmodule NornsWeb.Plugs.SessionAuth do
  @moduledoc """
  Session-based auth for the browser UI.

  - `?token=<api_key>` signs in and stores the key's identity in the session
  - Later requests load the account while the session still counts
    (`NornsWeb.DashboardSession`): a revoked or replaced key ends it
  - If not authenticated, assigns current_account: nil (LiveViews show auth prompt)
  """

  import Plug.Conn
  import Phoenix.Controller

  alias Norns.Accounts
  alias Norns.Accounts.ApiKey
  alias NornsWeb.DashboardSession

  def init(opts), do: opts

  def call(conn, _opts) do
    cond do
      token = conn.params["token"] ->
        with {:ok, _account, %ApiKey{} = key} <- Accounts.authenticate(token),
             true <- ApiKey.full?(key) do
          conn |> DashboardSession.sign_in(key) |> redirect(to: conn.request_path) |> halt()
        else
          _ -> assign(conn, :current_account, nil)
        end

      account_id = get_session(conn, :account_id) ->
        if DashboardSession.live?(get_session(conn)) do
          assign(conn, :current_account, Accounts.get_account!(account_id))
        else
          conn |> clear_session() |> assign(:current_account, nil)
        end

      true ->
        assign(conn, :current_account, nil)
    end
  end
end
