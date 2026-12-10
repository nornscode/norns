defmodule NornsWeb.AgentsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.Realms

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = Plug.Test.init_test_session(conn, %{tenant_id: tenant.id})

    lead =
      create_agent(tenant, %{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout", "scribe"]}}})

    scout = create_agent(tenant, %{name: "scout"})
    scribe = create_agent(tenant, %{name: "scribe"})
    %{conn: conn, tenant: tenant, lead: lead, scout: scout, scribe: scribe}
  end

  defp listed?(view, agent), do: has_element?(view, ~s(a[href="/agents/#{agent.id}"]), agent.name)

  test "lists entry points by default and includes sub-agents on request", ctx do
    {:ok, view, html} = live(ctx.conn, "/")

    assert listed?(view, ctx.lead)
    refute listed?(view, ctx.scout)
    assert html =~ "+2 sub-agents"
    assert html =~ "2 sub-agents hidden"

    view |> element("#filter-all") |> render_click()
    assert_patch(view, "/?subagents=1")

    assert listed?(view, ctx.scout)
    assert listed?(view, ctx.scribe)
    assert render(view) =~ "&larr; lead" or render(view) =~ "← lead"

    view |> element("#filter-entry-points") |> render_click()
    refute listed?(view, ctx.scout)
  end

  test "filters by realm", ctx do
    {:ok, other} = Realms.create_realm(ctx.tenant.id, %{"name" => "Other"})
    stranger = create_agent(ctx.tenant, %{name: "stranger", realm_id: other.id})

    {:ok, view, _html} = live(ctx.conn, "/?realm=other&subagents=1")

    assert listed?(view, stranger)
    refute listed?(view, ctx.lead)
    refute listed?(view, ctx.scout)
  end
end
