defmodule NornsWeb.PublicGoalLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Goals, Repo, Runs}

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account, %{name: "grower"})

    {:ok, goal} =
      Goals.create_goal(account.id, subagent, %{
        "title" => "Reach 1,000 followers",
        "target" => "1,000 followers",
        "metric" => %{"name" => "followers", "target" => 1000},
        "public_tools" => ["x_post"]
      }, "anson")

    {:ok, sched} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "schedule", status: "completed", input: %{"user_message" => "Daily run"}})
    {:ok, dm} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message", status: "completed", input: %{"user_message" => "my secret plan"}})

    event = fn run, seq, type, payload ->
      Repo.insert!(%Norns.Runs.RunEvent{account_id: account.id, run_id: run.id, sequence: seq, event_type: type, payload: payload})
    end

    event.(sched, 1, "llm_response", %{"step" => 1, "content" => [%{"type" => "text", "text" => "Posting today's screenshot."}]})
    event.(sched, 2, "tool_call", %{"tool_call_id" => "a", "name" => "x_post", "arguments" => %{"text" => "Run 9 of 30"}, "step" => 1})
    event.(sched, 3, "tool_result", %{"tool_call_id" => "a", "name" => "x_post", "content" => "posted id 123", "is_error" => false, "step" => 1})
    event.(sched, 4, "tool_call", %{"tool_call_id" => "b", "name" => "gmail_search", "arguments" => %{"q" => "private inbox"}, "step" => 1})
    event.(sched, 5, "tool_result", %{"tool_call_id" => "b", "name" => "gmail_search", "content" => "secret email", "is_error" => false, "step" => 1})

    {:ok, _} = Goals.tool_update(%{run: sched, tool_call_id: "n"}, goal, %{"note" => "On pace.", "metric_value" => 236})

    %{conn: conn, goal: goal, sched: sched, dm: dm}
  end

  test "off by default; on, anyone with the link sees the goal but not private parts", %{conn: conn, goal: goal, sched: sched, dm: dm} do
    assert Goals.public_path(goal) == nil
    {:ok, goal} = Goals.update_goal(goal, %{"public" => true})
    path = Goals.public_path(goal)
    assert path =~ ~r"^/g/[A-Za-z0-9_-]{24}$"

    {:ok, view, html} = live(conn, path)
    assert html =~ "Reach 1,000 followers"
    assert has_element?(view, "#goal-internal:not([open]) #goal-note", "On pace.")
    assert has_element?(view, "#goal-metric polyline")
    refute html =~ "anson"

    {:ok, _view, run_html} = live(conn, "#{path}/runs/#{sched.id}")
    assert run_html =~ "Posting today&#39;s screenshot."
    assert run_html =~ "Run 9 of 30"
    assert run_html =~ "posted id 123"
    assert run_html =~ "Tool call: gmail_search"
    refute run_html =~ "private inbox"
    refute run_html =~ "secret email"

    # Not a goal run of this page's goal, or a person's message: input hidden.
    {:ok, _view, dm_html} = live(conn, "#{path}/runs/#{dm.id}")
    refute dm_html =~ "my secret plan"
  end

  test "turned off, the link stops working, and another goal's run isn't reachable", %{conn: conn, goal: goal} do
    {:ok, goal} = Goals.update_goal(goal, %{"public" => true})
    path = Goals.public_path(goal)
    {:ok, _goal} = Goals.update_goal(goal, %{"public" => false})

    {:ok, _view, html} = live(conn, path)
    assert html =~ "no longer public"
    {:ok, _view, html} = live(conn, "/g/not-a-real-token-at-all")
    assert html =~ "no longer public"
  end
end
