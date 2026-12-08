defmodule NornsWeb.CostsLiveTest do
  use NornsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = Plug.Test.init_test_session(conn, %{tenant_id: tenant.id})

    agent = create_agent(tenant, %{name: "spender"})

    {:ok, run} =
      Norns.Runs.create_run(%{agent_id: agent.id, tenant_id: tenant.id, trigger_type: "message", input: %{}, status: "completed"})

    {:ok, _} =
      Norns.Runs.append_event(run, %{
        event_type: "llm_response",
        source: "system",
        payload: %{"content" => "ok", "step" => 1, "model" => "claude-haiku-4-5", "usage" => %{"input_tokens" => 2_000_000, "output_tokens" => 0}}
      })

    %{conn: conn, agent: agent, run: run}
  end

  test "asks for a token when not authenticated" do
    {:ok, _view, html} = live(Phoenix.ConnTest.build_conn(), "/costs")
    assert html =~ "Not authenticated"
  end

  test "lists agents with their spend", %{conn: conn, agent: agent} do
    {:ok, view, _html} = live(conn, "/costs")
    assert has_element?(view, "#agent-cost-#{agent.id}", "spender")
    assert has_element?(view, "#agent-cost-#{agent.id}", "$2.00")
    assert has_element?(view, "#costs-trend")
  end

  test "drills into one agent", %{conn: conn, agent: agent, run: run} do
    {:ok, view, html} = live(conn, "/costs/#{agent.id}?days=7")
    assert html =~ "claude-haiku-4-5"
    assert has_element?(view, "#run-cost-#{run.id}", "$2.00")
    assert has_element?(view, "#agent-trend")
  end
end
