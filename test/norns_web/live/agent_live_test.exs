defmodule NornsWeb.AgentLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Runs}

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  defp constellation(account, attrs \\ %{}) do
    lead =
      create_subagent(account, Map.merge(%{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout", "scribe"]}}}, attrs))

    scout = create_subagent(account, %{name: "scout", agent_id: lead.agent_id})
    scribe = create_subagent(account, %{name: "scribe", agent_id: lead.agent_id})
    {:ok, parent} = Runs.create_run(%{account_id: account.id, subagent_id: lead.id, trigger_type: "external"})
    {:ok, _} = Runs.create_run(%{account_id: account.id, subagent_id: scout.id, trigger_type: "subagent", parent_run_id: parent.id, depth: 1})
    {lead, scout, scribe}
  end

  test "the agents list links to an agent's page, which draws its subagent graph", %{conn: conn, account: account} do
    {lead, _scout, _scribe} = constellation(account)
    loner = create_subagent(account, %{name: "loner"})
    agent = Agents.default_agent!(account.id)

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, ~s(a[href="/agents/#{agent.slug}"]))

    {:ok, view, html} = live(conn, "/agents/#{agent.slug}")
    assert html =~ "2 entry points"
    assert html =~ "2 subagents"

    for name <- ["lead", "scout", "scribe", "loner"] do
      assert has_element?(view, ~s(#agent-graph a[data-subagent="#{name}"]))
    end

    assert has_element?(view, ~s(#agent-graph a[href="/subagents/#{lead.id}"]), "entry point")
    assert has_element?(view, ~s(#agent-graph a[href="/subagents/#{loner.id}"]), "entry point")
    assert has_element?(view, ~s(#agent-graph a[data-subagent="scout"]), "sub-agent")
    # One launch observed (solid, counted), one allowed and never used (dashed).
    assert has_element?(view, "#agent-graph path[stroke-dasharray]")
    assert render(view) =~ ~r/(×|&times;)1/
  end

  test "another account's agent redirects", %{conn: conn} do
    other = create_account()
    agent = Agents.default_agent!(other.id)
    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, "/agents/#{agent.id}")
  end

  test "the agent page lights up subagents and edges as runs move through them", %{conn: conn, account: account} do
    {lead, scout, _scribe} = constellation(account)
    agent = Agents.default_agent!(account.id)

    {:ok, view, _html} = live(conn, "/agents/#{agent.slug}")
    refute has_element?(view, ~s(#agent-graph a[data-active]))
    assert has_element?(view, "#agent-live", "Nothing running")

    {:ok, parent} = Runs.create_run(%{account_id: account.id, subagent_id: lead.id, trigger_type: "message", status: "running"})

    {:ok, child} =
      Runs.create_run(%{account_id: account.id, subagent_id: scout.id, trigger_type: "subagent", status: "running", parent_run_id: parent.id, origin_run_id: parent.id, depth: 1, origin: %{"kind" => "launch", "run_id" => parent.id}})

    Runs.broadcast_activity(child, :subagent_started)
    # Skip the debounce.
    send(view.pid, :refresh)

    assert has_element?(view, ~s(#agent-graph a[data-subagent="lead"][data-active]), "1 running")
    assert has_element?(view, ~s(#agent-graph a[data-subagent="scout"][data-active]), "1 running")
    refute has_element?(view, ~s(#agent-graph a[data-subagent="scribe"][data-active]))
    assert has_element?(view, ~s(#agent-graph path[data-live-edge="#{lead.id}-#{scout.id}"]))
    assert has_element?(view, ~s(#agent-live a[href="/subagents/#{scout.id}/runs/#{child.id}"]), "from run ##{parent.id}")

    {:ok, _} = Runs.update_run(child, %{status: "completed"})
    {:ok, _} = Runs.update_run(parent, %{status: "waiting"})
    send(view.pid, :refresh)

    refute has_element?(view, ~s(#agent-graph a[data-subagent="scout"][data-active]))
    assert has_element?(view, ~s(#agent-graph a[data-subagent="lead"][data-active]), "1 waiting")
    refute has_element?(view, "#agent-graph path[data-live-edge]")
  end
end
