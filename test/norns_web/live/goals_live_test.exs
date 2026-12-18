defmodule NornsWeb.GoalsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Goals, Runs}

  setup %{conn: conn} do
    account = create_account()
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})
    %{conn: conn, account: account}
  end

  test "says how to start one when there are no goals", %{conn: conn} do
    {:ok, view, _} = live(conn, "/goals")
    assert has_element?(view, "#goals-empty")
  end

  test "lists every Agent's goals, open ones first", %{conn: conn, account: account} do
    grower = create_subagent(account, %{name: "grower"})
    agent = Agents.get_agent(account.id, grower.agent_id)

    {:ok, open} =
      Goals.create_goal(account.id, grower, %{
        "title" => "Reach 1,000 followers",
        "target" => "1,000 followers",
        "metric" => %{"name" => "followers", "target" => 1000},
        "budget_usd" => 150,
        "milestones" => [%{"title" => "First 100", "check" => "followers >= 100"}]
      })

    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: grower.id, trigger_type: "schedule", status: "completed"})
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "c1"}, open, %{"metric_value" => 120})

    {:ok, other} = Agents.create_agent(account.id, %{"name" => "Inbox", "slug" => "inbox"})
    sorter = create_subagent(account, %{name: "sorter", agent_id: other.id})
    {:ok, old} = Goals.create_goal(account.id, sorter, %{"title" => "Clear the backlog", "target" => "Inbox empty"})
    {:ok, _} = Goals.update_goal(old, %{"status" => "done"}, "dashboard")

    {:ok, view, html} = live(conn, "/goals")
    assert has_element?(view, ~s(#goals-open a[href="/agents/#{agent.slug}/goals/#{open.id}"]), "Reach 1,000 followers")
    assert has_element?(view, ~s(#goals-finished a[href="/agents/inbox/goals/#{old.id}"]), "Clear the backlog")
    assert html =~ "/ $150.00"
    assert has_element?(view, "#goal-#{open.id}", "120")
    assert has_element?(view, "#goal-#{open.id}", "0/1 milestones")

    {:ok, _} = Goals.update_goal(open, %{"status" => "paused"}, "dashboard")
    assert has_element?(view, "#goal-#{open.id}", "paused")
  end
end
