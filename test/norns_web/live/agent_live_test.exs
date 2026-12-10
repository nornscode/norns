defmodule NornsWeb.AgentLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    tenant = create_tenant()
    conn = Plug.Test.init_test_session(conn, %{tenant_id: tenant.id})
    %{conn: conn, tenant: tenant}
  end

  describe "system prompt" do
    test "a short prompt is shown whole, with no toggle", %{conn: conn, tenant: tenant} do
      agent = create_agent(tenant, %{system_prompt: "You are a test agent."})

      {:ok, view, _html} = live(conn, "/agents/#{agent.id}")

      refute has_element?(view, "button[phx-click=toggle_prompt]")
      refute has_element?(view, "#system-prompt.overflow-hidden")
    end

    test "a long prompt starts clamped and expands on request", %{conn: conn, tenant: tenant} do
      prompt = Enum.map_join(1..40, "\n", &"Rule #{&1}: do the thing.")
      agent = create_agent(tenant, %{system_prompt: prompt})

      {:ok, view, _html} = live(conn, "/agents/#{agent.id}")

      assert has_element?(view, "#system-prompt.overflow-hidden")
      assert has_element?(view, "button[phx-click=toggle_prompt]", "show all")

      view |> element("button[phx-click=toggle_prompt]") |> render_click()

      refute has_element?(view, "#system-prompt.overflow-hidden")
      assert has_element?(view, "button[phx-click=toggle_prompt]", "collapse")
      assert render(view) =~ "Rule 40: do the thing."

      view |> element("button[phx-click=toggle_prompt]") |> render_click()

      assert has_element?(view, "#system-prompt.overflow-hidden")
    end
  end

  describe "agent graph" do
    setup %{tenant: tenant} do
      lead =
        create_agent(tenant, %{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout"]}}})

      scout = create_agent(tenant, %{name: "scout", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["digger"]}}})
      digger = create_agent(tenant, %{name: "digger"})
      %{lead: lead, scout: scout, digger: digger}
    end

    test "an entry point draws what it launches, all the way down", %{conn: conn, lead: lead} do
      {:ok, view, html} = live(conn, "/agents/#{lead.id}")

      assert html =~ "entry point"
      for name <- ["lead", "scout", "digger"], do: assert(has_element?(view, ~s(#agent-graph a[data-agent="#{name}"])))
      refute has_element?(view, "#launched-by")
    end

    test "a sub-agent names its launchers and draws only its own subtree", %{conn: conn, scout: scout, lead: lead} do
      {:ok, view, _html} = live(conn, "/agents/#{scout.id}")

      assert has_element?(view, ~s(#launched-by a[href="/agents/#{lead.id}"]), "lead")
      assert has_element?(view, ~s(#agent-graph a[data-agent="digger"]))
      refute has_element?(view, ~s(#agent-graph a[data-agent="lead"]))
    end

    test "a leaf has no graph", %{conn: conn, digger: digger} do
      {:ok, view, _html} = live(conn, "/agents/#{digger.id}")
      refute has_element?(view, "#agent-graph")
    end

    test "the role can be pinned from the config form", %{conn: conn, digger: digger} do
      {:ok, view, _html} = live(conn, "/agents/#{digger.id}")

      view |> element("button[phx-click=toggle_config_edit]") |> render_click()
      assert render(view) =~ "auto (sub-agent)"

      view
      |> form("form[phx-submit=save_config]", %{role: "entry_point"})
      |> render_submit()

      assert Norns.Agents.get_agent!(digger.id).role == "entry_point"
      assert render(view) =~ "pinned"
    end
  end
end
