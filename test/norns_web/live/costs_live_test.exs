defmodule NornsWeb.CostsLiveTest do
  use NornsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})

    subagent = create_subagent(account, %{name: "spender"})

    {:ok, run} =
      Norns.Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "completed"})

    {:ok, _} =
      Norns.Runs.append_event(run, %{
        event_type: "llm_response",
        source: "system",
        payload: %{"content" => "ok", "step" => 1, "model" => "claude-haiku-4-5", "usage" => %{"input_tokens" => 2_000_000, "output_tokens" => 0}}
      })

    %{conn: conn, subagent: subagent, run: run}
  end

  test "asks for a token when not authenticated" do
    {:ok, _view, html} = live(Phoenix.ConnTest.build_conn(), "/costs")
    assert html =~ "Not authenticated"
  end

  test "lists Agents with their spend and drills into their subagents", %{conn: conn, subagent: subagent} do
    {:ok, view, _html} = live(conn, "/costs")
    assert has_element?(view, "#agent-cost-#{subagent.agent_id}", "$2.00")
    refute has_element?(view, "#subagent-cost-#{subagent.id}")
    assert has_element?(view, "#costs-trend")

    view |> element("#agent-cost-#{subagent.agent_id} a") |> render_click()
    assert_patch(view, "/costs?days=30&agent_id=#{subagent.agent_id}")
    assert has_element?(view, "#subagent-cost-#{subagent.id}", "spender")
    assert has_element?(view, "#subagent-cost-#{subagent.id}", "$2.00")
  end

  test "drills into one agent", %{conn: conn, subagent: subagent, run: run} do
    {:ok, view, html} = live(conn, "/costs/#{subagent.id}?days=7")
    assert html =~ "claude-haiku-4-5"
    assert has_element?(view, "#run-cost-#{run.id}", "$2.00")
    assert has_element?(view, "#agent-trend")
    assert has_element?(view, "nav.crumbs a[href='/costs?days=7&agent_id=#{subagent.agent_id}']")
  end
end
