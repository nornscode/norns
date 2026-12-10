defmodule NornsWeb.RealmLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Realms, Runs}

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = Plug.Test.init_test_session(conn, %{tenant_id: tenant.id})
    %{conn: conn, tenant: tenant}
  end

  defp constellation(tenant, attrs \\ %{}) do
    lead =
      create_agent(tenant, Map.merge(%{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout", "scribe"]}}}, attrs))

    scout = create_agent(tenant, %{name: "scout", realm_id: lead.realm_id})
    scribe = create_agent(tenant, %{name: "scribe", realm_id: lead.realm_id})
    {:ok, parent} = Runs.create_run(%{tenant_id: tenant.id, agent_id: lead.id, trigger_type: "external"})
    {:ok, _} = Runs.create_run(%{tenant_id: tenant.id, agent_id: scout.id, trigger_type: "subagent", parent_run_id: parent.id, depth: 1})
    {lead, scout, scribe}
  end

  test "the realms list links to a realm's page, which draws its agent graph", %{conn: conn, tenant: tenant} do
    {lead, _scout, _scribe} = constellation(tenant)
    loner = create_agent(tenant, %{name: "loner"})
    realm = Realms.default_realm!(tenant.id)

    {:ok, view, _html} = live(conn, "/realms")
    assert has_element?(view, ~s(a[href="/realms/#{realm.id}"]))

    {:ok, view, html} = live(conn, "/realms/#{realm.id}")
    assert html =~ "2 entry points"
    assert html =~ "2 sub-agents"

    for name <- ["lead", "scout", "scribe", "loner"] do
      assert has_element?(view, ~s(#realm-graph a[data-agent="#{name}"]))
    end

    assert has_element?(view, ~s(#realm-graph a[href="/agents/#{lead.id}"]), "entry point")
    assert has_element?(view, ~s(#realm-graph a[href="/agents/#{loner.id}"]), "entry point")
    assert has_element?(view, ~s(#realm-graph a[data-agent="scout"]), "sub-agent")
    # One launch observed (solid, counted), one allowed and never used (dashed).
    assert has_element?(view, "#realm-graph path[stroke-dasharray]")
    assert render(view) =~ ~r/(×|&times;)1/
  end

  test "another tenant's realm redirects", %{conn: conn} do
    other = create_tenant()
    realm = Realms.default_realm!(other.id)
    assert {:error, {:live_redirect, %{to: "/realms"}}} = live(conn, "/realms/#{realm.id}")
  end
end
