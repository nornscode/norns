defmodule NornsWeb.RunLiveTest do
  use NornsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ecto.Query, only: [from: 2]

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = Plug.Test.init_test_session(conn, %{tenant_id: tenant.id})
    agent = create_agent(tenant, %{name: "alpha"})

    {:ok, run} =
      Norns.Runs.create_run(%{
        agent_id: agent.id,
        tenant_id: tenant.id,
        trigger_type: "message",
        input: %{},
        status: "completed"
      })

    %{conn: conn, tenant: tenant, agent: agent, run: run}
  end

  test "from /runs, back goes to all runs and the agent is still linked", %{conn: conn, agent: agent, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")

    assert has_element?(view, ~s(#run-back[href="/runs"]))
    assert has_element?(view, ~s(#run-agent[href="/agents/#{agent.id}"]), "alpha")
  end

  test "back to /runs keeps the list's filters", %{conn: conn, agent: agent, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}?agent_id=#{agent.id}&status=completed")

    assert has_element?(view, ~s(#run-back[href="/runs?agent_id=#{agent.id}&status=completed"]))
  end

  test "from an agent, back goes to that agent", %{conn: conn, agent: agent, run: run} do
    {:ok, view, _html} = live(conn, "/agents/#{agent.id}/runs/#{run.id}")

    assert has_element?(view, ~s(#run-back[href="/agents/#{agent.id}"]), "alpha")
    refute has_element?(view, "#run-agent")
  end

  test "a run under the wrong agent redirects to its own agent", %{conn: conn, tenant: tenant, agent: agent, run: run} do
    other = create_agent(tenant, %{name: "beta"})
    path = "/agents/#{agent.id}/runs/#{run.id}"

    assert {:error, {:live_redirect, %{to: ^path}}} = live(conn, "/agents/#{other.id}/runs/#{run.id}")
  end

  test "the agent page links runs under the agent", %{conn: conn, agent: agent, run: run} do
    {:ok, view, _html} = live(conn, "/agents/#{agent.id}")

    assert has_element?(view, ~s(a[href="/agents/#{agent.id}/runs/#{run.id}"]))
  end

  test "pages title the browser tab and link over the socket", %{conn: conn, agent: agent, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    assert page_title(view) == "Run ##{run.id} · alpha"
    assert has_element?(view, ~s(#run-back[data-phx-link="redirect"]))
    assert has_element?(view, ~s(#sidebar-nav a[href="/runs"][data-phx-link="redirect"]))

    {:ok, view, _html} = live(conn, "/agents/#{agent.id}")
    assert page_title(view) == "alpha"

    {:ok, view, _html} = live(conn, "/runs")
    assert page_title(view) == "Runs"

    {:ok, view, _html} = live(conn, "/costs/#{agent.id}")
    assert page_title(view) == "Costs · alpha"
  end

  test "the run page tells the story of the request across agents", %{conn: conn, tenant: tenant, agent: agent, run: run} do
    helper = create_agent(tenant, %{name: "helper", realm_id: agent.realm_id})

    {:ok, child} =
      Norns.Runs.create_run(%{
        agent_id: helper.id,
        tenant_id: tenant.id,
        trigger_type: "message",
        status: "running",
        input: %{"user_message" => "remind Anson about the dentist"},
        origin_run_id: run.id,
        origin: %{"kind" => "run", "run_id" => run.id}
      })

    later = DateTime.add(run.inserted_at, 3 * 86_400, :second)
    Norns.Repo.update_all(from(r in Norns.Runs.Run, where: r.id == ^child.id), set: [inserted_at: later])

    {:ok, view, _html} = live(conn, "/agents/#{helper.id}/runs/#{child.id}")

    assert has_element?(view, "#run-story", "2 runs across 2 agents")
    assert has_element?(view, ~s(#run-story li[data-story-run="#{run.id}"] a[href="/agents/#{agent.id}/runs/#{run.id}"]), "alpha")
    assert has_element?(view, ~s(#run-story li[data-story-run="#{child.id}"]), "started by a tool")
    assert has_element?(view, ~s(#run-story li[data-story-run="#{child.id}"]), "remind Anson")
    assert has_element?(view, "#run-story", "3 days later")

    # A run joining the request shows up live.
    {:ok, third} =
      Norns.Runs.create_run(%{agent_id: agent.id, tenant_id: tenant.id, trigger_type: "message", status: "running", origin_run_id: child.id, origin: %{"kind" => "run", "run_id" => child.id}})

    Norns.Runs.broadcast_activity(third, :agent_started)
    send(view.pid, :reload_story)
    assert has_element?(view, ~s(#run-story li[data-story-run="#{third.id}"]))
  end

  test "a run alone has no story section", %{conn: conn, run: run} do
    {:ok, view, _html} = live(conn, "/runs/#{run.id}")
    refute has_element?(view, "#run-story")
  end
end
