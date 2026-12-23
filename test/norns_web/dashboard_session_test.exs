defmodule NornsWeb.DashboardSessionTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.Accounts

  setup %{conn: conn} do
    account = create_account()
    {:ok, key} = Accounts.create_admin_key(account.id, "laptop")
    conn = get(conn, "/?token=#{key.token}")
    assert redirected_to(conn) == "/"
    %{conn: recycle(conn), account: account, key: key}
  end

  test "a key signs the dashboard in", %{conn: conn, account: account} do
    assert get(conn, "/workers").assigns.current_account.id == account.id
  end

  for {what, end_key} <- [revoking: :revoke_api_key, replacing: :rotate_api_key] do
    test "#{what} the key ends its session and closes open pages", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, "/workers")
      apply(Accounts, unquote(end_key), [account.id, "laptop"])
      assert_redirect(view, "/")

      conn = get(conn, "/workers")
      assert conn.assigns.current_account == nil
      assert html_response(conn, 200) =~ "Not authenticated"
      refute get_session(conn, :account_id)
    end
  end

  test "another key's end changes nothing", %{conn: conn, account: account} do
    {:ok, _} = Accounts.create_admin_key(account.id, "other")
    {:ok, view, _html} = live(conn, "/workers")
    :ok = Accounts.revoke_api_key(account.id, "other")
    assert render(view) =~ "sign out"
  end

  test "a session from before keys were recorded is signed out", %{account: account} do
    conn = build_conn() |> Plug.Test.init_test_session(%{account_id: account.id}) |> get("/workers")
    assert conn.assigns.current_account == nil
  end

  def member?(session), do: session["member_id"] == 1

  test "an embedding app vouches for its own sessions", %{account: account} do
    Application.put_env(:norns, :dashboard_session_check, {__MODULE__, :member?})
    on_exit(fn -> Application.delete_env(:norns, :dashboard_session_check) end)

    for {member, signed_in?} <- [{1, true}, {2, false}] do
      conn = build_conn() |> Plug.Test.init_test_session(%{account_id: account.id, member_id: member}) |> get("/workers")
      assert (conn.assigns.current_account != nil) == signed_in?
    end
  end
end
