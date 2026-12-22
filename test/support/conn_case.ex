defmodule NornsWeb.ConnCase do
  @moduledoc "Test case template for controller tests."

  use ExUnit.CaseTemplate

  using do
    quote do
      import Plug.Conn
      import Phoenix.ConnTest
      import Norns.DataCase, only: [create_account: 0, create_account: 1, create_subagent: 1, create_subagent: 2]
      import NornsWeb.ConnCase

      @endpoint NornsWeb.Endpoint
    end
  end

  setup tags do
    Norns.TestSandbox.setup(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc "Sign a browser in to the account's dashboard, with a key of its own."
  def log_in(conn, account) do
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "dashboard")
    conn |> Plug.Test.init_test_session(%{}) |> NornsWeb.DashboardSession.sign_in(key)
  end

  @doc "Build an authenticated connection for an account."
  def authenticated_conn(conn, account) do
    # The account's full-power "test" key, made on first use.
    token =
      case Norns.Repo.get_by(Norns.Accounts.ApiKey, account_id: account.id, name: "test") do
        %{token: token} -> token
        nil -> Norns.Accounts.create_admin_key(account.id, "test") |> elem(1) |> Map.fetch!(:token)
      end

    conn
    |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
    |> Plug.Conn.put_req_header("content-type", "application/json")
  end
end
