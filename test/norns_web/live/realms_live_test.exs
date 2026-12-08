defmodule NornsWeb.RealmsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Realms, Tenants}

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = Plug.Test.init_test_session(conn, %{tenant_id: tenant.id})
    %{conn: conn, tenant: tenant}
  end

  test "creates a realm, mints a key for it shown once, and revokes it", %{conn: conn, tenant: tenant} do
    {:ok, view, html} = live(conn, "/realms")
    assert html =~ "default"

    view |> form("form[phx-submit=create_realm]", %{name: "GoodHype"}) |> render_submit()
    realm = Realms.get_realm_by_slug(tenant.id, "goodhype")
    assert realm

    html =
      view
      |> form("form[phx-submit=create_key]", %{name: "gh-prod", access: "some", realm_ids: [to_string(realm.id)]})
      |> render_submit()

    [key] = Tenants.list_api_keys(tenant.id)
    assert key.scope == %{"kind" => "api", "realms" => [realm.id]}
    assert html =~ key.token
    assert html =~ "realms: goodhype"

    view |> element("button[phx-click=revoke_key][phx-value-name=gh-prod]") |> render_click()
    assert Tenants.list_api_keys(tenant.id) == []
    refute render(view) =~ key.token
  end
end
