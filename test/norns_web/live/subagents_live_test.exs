defmodule NornsWeb.SubagentsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.Agents

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})

    lead =
      create_subagent(account, %{name: "lead", model_config: %{"subagents" => %{"mode" => "allowlist", "allowed_agents" => ["scout", "scribe"]}}})

    scout = create_subagent(account, %{name: "scout"})
    scribe = create_subagent(account, %{name: "scribe"})
    %{conn: conn, account: account, lead: lead, scout: scout, scribe: scribe}
  end

  defp listed?(view, subagent), do: has_element?(view, ~s(a[href="/subagents/#{subagent.id}"]), subagent.name)

  test "lists entry points by default and includes sub-agents on request", ctx do
    {:ok, view, html} = live(ctx.conn, "/subagents")

    assert listed?(view, ctx.lead)
    refute listed?(view, ctx.scout)
    assert html =~ "+2 sub-agents"
    assert html =~ "2 sub-agents hidden"

    view |> element("#filter-all") |> render_click()
    assert_patch(view, "/subagents?subagents=1")

    assert listed?(view, ctx.scout)
    assert listed?(view, ctx.scribe)
    assert render(view) =~ "&larr; lead" or render(view) =~ "← lead"

    view |> element("#filter-entry-points") |> render_click()
    refute listed?(view, ctx.scout)
  end

  test "filters by agent", ctx do
    {:ok, other} = Agents.create_agent(ctx.account.id, %{"name" => "Other"})
    stranger = create_subagent(ctx.account, %{name: "stranger", agent_id: other.id})

    {:ok, view, _html} = live(ctx.conn, "/subagents?agent=other&subagents=1")

    assert listed?(view, stranger)
    refute listed?(view, ctx.lead)
    refute listed?(view, ctx.scout)
  end
end
