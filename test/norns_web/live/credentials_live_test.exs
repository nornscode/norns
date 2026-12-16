defmodule NornsWeb.CredentialsLiveTest do
  use NornsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Norns.{Credentials, Runs}

  setup %{conn: conn} do
    account = create_account()
    %{conn: Plug.Test.init_test_session(conn, %{account_id: account.id}), account: account}
  end

  test "lists credentials, who names them and recent calls; adds and deletes", %{conn: conn, account: account} do
    subagent = create_subagent(account, %{name: "coder", model_config: %{"tools" => %{"credentials" => ["github"]}}})
    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "external"})

    {:ok, _} =
      Credentials.create_credential(%{"account_id" => account.id, "name" => "github", "hosts" => ["api.github.com"]}, "ghp_secret")

    {:ok, _} =
      Runs.append_event(run, %{
        event_type: "credential_used",
        source: "system",
        payload: %{"credential" => "github", "method" => "GET", "host" => "api.github.com", "path" => "/user", "status" => 200}
      })

    {:ok, view, html} = live(conn, "/credentials")
    assert html =~ "github"
    assert html =~ "used by coder"
    assert html =~ "GET api.github.com/user"
    refute html =~ "ghp_secret"

    html =
      view
      |> form(~s(form[phx-submit="create"]), %{"name" => "stripe", "hosts" => "api.stripe.com", "secret" => "sk_test"})
      |> render_submit()

    assert html =~ "stripe"
    assert html =~ "no subagent names it yet"

    id = Credentials.get_credential(account.id, "stripe").id
    view |> element(~s(button[phx-value-id="#{id}"])) |> render_click()
    assert Credentials.get_credential(account.id, "stripe") == nil
  end
end
