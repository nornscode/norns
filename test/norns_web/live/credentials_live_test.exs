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
      Credentials.create_credential(%{"account_id" => account.id, "name" => "github", "shared_with" => [subagent.agent_id], "hosts" => ["api.github.com"]}, "ghp_secret")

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
      |> form(~s(form[phx-submit="create"]), %{"name" => "stripe", "agent_id" => "all", "hosts" => "api.stripe.com", "secret" => "sk_test"})
      |> render_submit()

    assert html =~ "stripe"
    assert html =~ "no subagent names it yet"

    id = Credentials.get_credential(account.id, "stripe").id
    view |> element(~s(button[phx-value-id="#{id}"])) |> render_click()
    assert Credentials.get_credential(account.id, "stripe") == nil
  end

  test "shares a credential with an Agent that was blocked", %{conn: conn, account: account} do
    subagent = create_subagent(account, %{name: "coder", model_config: %{"tools" => %{"credentials" => ["github"]}}})

    {:ok, credential} =
      Credentials.create_credential(%{"account_id" => account.id, "name" => "github", "hosts" => ["api.github.com"]}, "x")

    {:ok, view, html} = live(conn, "/credentials")
    assert html =~ "no agent yet"
    assert html =~ "blocked for coder"

    html = view |> form("#share-form-#{credential.id}", %{"agents" => [to_string(subagent.agent_id)]}) |> render_submit()
    assert html =~ "used by coder"
    assert Credentials.get_credential(account.id, "github").shared_with == [subagent.agent_id]
  end

  test "shows personal sign-ins and revokes one", %{conn: conn, account: account} do
    {:ok, agent} = Norns.Agents.create_agent(account.id, %{"slug" => "pa", "name" => "pa"})

    {:ok, provider} =
      Norns.OAuth.create_provider(
        %{"account_id" => account.id, "name" => "google", "preset" => "google", "client_id" => "cid",
          "scopes" => ["https://www.googleapis.com/auth/gmail.readonly"]},
        "sec"
      )

    grant =
      %Norns.OAuth.Grant{}
      |> Norns.OAuth.Grant.changeset(%{account_id: account.id, agent_id: agent.id, provider_id: provider.id,
        person_id: "owner", identity: "me@example.com"})
      |> Norns.Repo.insert!()

    {:ok, view, html} = live(conn, "/credentials")
    assert html =~ "Personal sign-ins"
    assert html =~ "gmail.readonly"
    assert html =~ "me@example.com"

    view |> element(~s(button[phx-click="revoke_grant"][phx-value-id="#{grant.id}"])) |> render_click()
    assert Norns.OAuth.get_grant(account.id, grant.id) == nil
    refute render(view) =~ "me@example.com"
  end
end
