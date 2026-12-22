defmodule NornsWeb.ConnectionsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Connections}
  alias Norns.Agents.Definition

  setup %{conn: conn} do
    account = create_account()
    {:ok, mimir} = Agents.create_agent(account.id, %{name: "mimir", slug: "mimir"})

    {:ok, _} =
      Definition.push(account.id, mimir, %{
        "subagents" => [%{"name" => "mimir-agent", "system_prompt" => "Hi."}]
      })

    {:ok, slack} =
      Connections.create_connection(%{
        "account_id" => account.id,
        "name" => "slack",
        "connector" => "slack"
      })

    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, slack: slack, mimir: mimir}
  end

  test "a route is added and removed from the connection page", %{
    conn: conn,
    slack: slack,
    mimir: mimir
  } do
    {:ok, view, html} = live(conn, "/connections/#{slack.id}")
    assert html =~ "Nothing hears this connection yet"

    html =
      view
      |> form("#add-route", %{
        "target" => "#{mimir.id}:mimir-agent",
        "takes" => "mentions",
        "chats" => "#eng"
      })
      |> render_submit()

    assert html =~ "mentions · in #eng"
    assert [route] = Connections.list_routes(slack)
    assert route.match == %{"mention" => true, "chats" => ["#eng"]}

    view |> element("button[phx-click=remove_route]") |> render_click()
    assert Connections.list_routes(slack) == []
  end

  test "an email connection's settings can be changed on its page", %{conn: conn, slack: slack} do
    {:ok, email} =
      Connections.create_connection(%{
        "account_id" => slack.account_id,
        "name" => "support",
        "connector" => "email",
        "config" => %{"address" => "support", "other" => "kept"}
      })

    {:ok, view, html} = live(conn, "/connections/#{email.id}")
    assert html =~ "Who may write to it"
    refute html =~ "Secrets set"

    view |> form("#config", %{"config" => %{"address" => "", "allow" => " @example.com "}}) |> render_submit()

    assert Connections.get_connection!(email.id).config == %{"allow" => "@example.com", "other" => "kept"}

    {:ok, view, _} = live(conn, "/connections/#{slack.id}")
    refute has_element?(view, "#config")
  end
end
