defmodule NornsWeb.Plugs.SessionAuth do
  @moduledoc """
  Session-based auth for the browser UI.

  - ?token=<api_key> in query params authenticates and stores in session
  - Session account_id is loaded on subsequent requests
  - If not authenticated, assigns current_account: nil (LiveViews show auth prompt)
  """

  import Plug.Conn
  import Phoenix.Controller

  def init(opts), do: opts

  def call(conn, _opts) do
    cond do
      # Token in query params — authenticate and store in session
      token = conn.params["token"] ->
        case Norns.Accounts.get_account_by_api_key(token) do
          {:ok, account} ->
            conn
            |> put_session(:account_id, account.id)
            |> assign(:current_account, account)
            |> redirect(to: conn.request_path)
            |> halt()

          _ ->
            conn |> assign(:current_account, nil)
        end

      # Account ID in session — load it (clear stale sessions if account was deleted)
      account_id = get_session(conn, :account_id) ->
        try do
          account = Norns.Accounts.get_account!(account_id)
          assign(conn, :current_account, account)
        rescue
          _ ->
            conn
            |> delete_session(:account_id)
            |> assign(:current_account, nil)
        end

      true ->
        assign(conn, :current_account, nil)
    end
  end
end
