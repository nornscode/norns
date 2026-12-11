defmodule NornsWeb.SubagentLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  describe "system prompt" do
    test "a short prompt is shown whole, with no toggle", %{conn: conn, account: account} do
      subagent = create_subagent(account, %{system_prompt: "You are a test agent."})

      {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}")

      refute has_element?(view, "button[phx-click=toggle_prompt]")
      refute has_element?(view, "#system-prompt.overflow-hidden")
    end

    test "a long prompt starts clamped and expands on request", %{conn: conn, account: account} do
      prompt = Enum.map_join(1..40, "\n", &"Rule #{&1}: do the thing.")
      subagent = create_subagent(account, %{system_prompt: prompt})

      {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}")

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
    setup %{account: account} do
      lead =
        create_subagent(account, %{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout"]}}})

      scout = create_subagent(account, %{name: "scout", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["digger"]}}})
      digger = create_subagent(account, %{name: "digger"})
      %{lead: lead, scout: scout, digger: digger}
    end

    test "an entry point draws what it launches, all the way down", %{conn: conn, lead: lead} do
      {:ok, view, html} = live(conn, "/subagents/#{lead.id}")

      assert html =~ "entry point"
      for name <- ["lead", "scout", "digger"], do: assert(has_element?(view, ~s(#agent-graph a[data-subagent="#{name}"])))
      refute has_element?(view, "#launched-by")
    end

    test "a sub-agent names its launchers and draws only its own subtree", %{conn: conn, scout: scout, lead: lead} do
      {:ok, view, _html} = live(conn, "/subagents/#{scout.id}")

      assert has_element?(view, ~s(#launched-by a[href="/subagents/#{lead.id}"]), "lead")
      assert has_element?(view, ~s(#agent-graph a[data-subagent="digger"]))
      refute has_element?(view, ~s(#agent-graph a[data-subagent="lead"]))
    end

    test "a leaf has no graph", %{conn: conn, digger: digger} do
      {:ok, view, _html} = live(conn, "/subagents/#{digger.id}")
      refute has_element?(view, "#agent-graph")
    end

    test "the role can be pinned from the config form", %{conn: conn, digger: digger} do
      {:ok, view, _html} = live(conn, "/subagents/#{digger.id}")

      view |> element("button[phx-click=toggle_config_edit]") |> render_click()
      assert render(view) =~ "auto (sub-agent)"

      view
      |> form("form[phx-submit=save_config]", %{role: "entry_point"})
      |> render_submit()

      assert Norns.Subagents.get_subagent!(digger.id).role == "entry_point"
      assert render(view) =~ "pinned"
    end
  end

  describe "archive" do
    test "archives the subagent; a running one asks first", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      {:ok, _} = Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "running"})

      {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}")

      view |> element("#archive-subagent") |> render_click()
      assert render(view) =~ "has a run under way"
      refute Norns.Subagents.get_subagent!(subagent.id).archived_at

      view |> element("button[phx-value-force=true]") |> render_click()
      assert Norns.Subagents.get_subagent!(subagent.id).archived_at
      assert has_element?(view, "#archived-badge")
      refute has_element?(view, "#archive-subagent")
    end
  end

  describe "restore" do
    test "brings an archived subagent back", %{conn: conn, account: account} do
      subagent = create_subagent(account)
      :ok = Norns.Subagents.archive(account.id, subagent.id)

      {:ok, view, _html} = live(conn, "/subagents/#{subagent.id}")
      view |> element("#restore-subagent") |> render_click()

      assert Norns.Subagents.get_subagent!(subagent.id).archived_at == nil
      assert has_element?(view, "#archive-subagent")
    end
  end
end
