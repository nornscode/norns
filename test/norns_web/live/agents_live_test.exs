defmodule NornsWeb.AgentsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Accounts}
  alias Norns.Accounts.ApiKey

  setup %{conn: conn} do
    account = create_account()
    conn = log_in(conn, account)
    %{conn: conn, account: account}
  end

  test "the home page lists agents with their entry points, and creates one", %{conn: conn, account: account} do
    create_subagent(account, %{name: "front-door"})

    {:ok, view, html} = live(conn, "/")
    assert html =~ "default"
    assert html =~ "front-door"
    assert has_element?(view, ~s(a[href="/agents/default"]))

    view |> form("form[phx-submit=create_agent]", %{name: "GoodHype"}) |> render_submit()
    assert Agents.get_agent_by_slug(account.id, "goodhype")
    assert has_element?(view, ~s(a[href="/agents/goodhype"]))
  end

  test "the list shows a few entry points and folds the rest into +N", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Busy"})
    for n <- 1..5, do: create_subagent(account, %{name: "door-#{n}", agent_id: agent.id})

    {:ok, view, _html} = live(conn, "/")
    row = "#agent-#{agent.id}"
    assert has_element?(view, row, "door-3")
    refute has_element?(view, row <> " code", "door-4")
    assert has_element?(view, row <> ~s( span[title="door-4, door-5"]), "+2 more")
  end

  test "the keys page mints a key for some agents, shown once, and revokes it", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "GoodHype"})

    {:ok, view, _html} = live(conn, "/keys")

    html =
      view
      |> form("form[phx-submit=create_key]", %{name: "gh-prod", access: "some", agent_ids: [to_string(agent.id)]})
      |> render_submit()

    assert [key] = Enum.reject(Accounts.list_api_keys(account.id), &(&1.name == "dashboard"))
    assert key.scope == %{"kind" => "api", "agents" => [agent.id]}
    # Shown once on the page; the table keeps only its hash.
    [token] = Regex.run(~r/nrn_[A-Za-z0-9_\-]+/, html)
    assert key.token == nil and key.token_hash == ApiKey.hash(token)
    assert {:ok, _, %{name: "gh-prod"}} = Accounts.authenticate(token)
    assert html =~ "agents: goodhype"

    view |> element("button[phx-click=revoke_key][phx-value-name=gh-prod]") |> render_click()
    assert [%{name: "dashboard"}] = Accounts.list_api_keys(account.id)
    refute render(view) =~ token
  end

  test "archive takes an agent and its subagents off the home page", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Old Fulla", slug: "old-fulla"})
    sub = create_subagent(account, %{name: "old-door", agent_id: agent.id})

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, ~s(a[href="/agents/old-fulla"]))

    view |> element(~s(button[phx-click=delete_agent][phx-value-id="#{agent.id}"])) |> render_click()

    refute has_element?(view, ~s(a[href="/agents/old-fulla"]))
    assert Agents.get_agent(account.id, agent.id).archived_at
    assert Norns.Subagents.get_subagent!(sub.id).archived_at
  end

  test "archived agents show on request and can be restored", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Old Fulla", slug: "old-fulla"})
    sub = create_subagent(account, %{name: "old-door", agent_id: agent.id})
    {:ok, :archived} = Agents.delete_agent(account.id, agent.id)

    {:ok, view, _html} = live(conn, "/")
    refute has_element?(view, "#archived-agents")

    view |> element("#toggle-archived") |> render_click()
    assert has_element?(view, "#archived-agents", "Old Fulla")

    view |> element(~s(button[phx-click=restore_agent][phx-value-id="#{agent.id}"])) |> render_click()
    assert Agents.get_agent(account.id, agent.id).archived_at == nil
    assert Norns.Subagents.get_subagent!(sub.id).archived_at == nil
    assert has_element?(view, ~s(button[phx-click=delete_agent][phx-value-id="#{agent.id}"]))
  end

  test "an archived agent's page lists its subagents and restores it", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Old Fulla", slug: "old-fulla"})
    create_subagent(account, %{name: "old-door", agent_id: agent.id})
    {:ok, :archived} = Agents.delete_agent(account.id, agent.id)

    {:ok, view, _html} = live(conn, "/agents/old-fulla")
    assert has_element?(view, "#archived-subagents", "old-door")
    refute has_element?(view, "#agent-graph")

    view |> element("#restore-agent") |> render_click()
    refute has_element?(view, "#archived-badge")
    refute has_element?(view, "#archived-subagents")
  end

  test "the agent page renames an agent and follows the new slug", %{conn: conn, account: account} do
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Fulla", slug: "fulla"})

    {:ok, view, _html} = live(conn, "/agents/fulla")
    view |> element("#rename-agent") |> render_click()

    assert {:error, {:live_redirect, %{to: "/agents/pls"}}} =
             view |> form("#rename-form", %{name: "pls", slug: "pls"}) |> render_submit()

    assert %{name: "pls", slug: "pls"} = Agents.get_agent(account.id, agent.id)
  end
end
