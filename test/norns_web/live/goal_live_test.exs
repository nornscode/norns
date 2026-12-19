defmodule NornsWeb.GoalLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Ecto.Query, only: [where: 2]

  alias Norns.{Agents, Goals, Runs}

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account, %{name: "grower"})
    agent = Agents.get_agent(account.id, subagent.agent_id)
    conn = Plug.Test.init_test_session(conn, %{account_id: account.id})

    {:ok, goal} =
      Goals.create_goal(account.id, subagent, %{
        "title" => "Reach 1,000 followers",
        "target" => "1,000 followers by the deadline",
        "done_when" => ["Follower count is at least 1,000"],
        "metric" => %{"name" => "followers", "target" => 1000},
        "budget_usd" => 150,
        "milestones" => [%{"title" => "First 100", "check" => "followers >= 100"}]
      })

    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "schedule", status: "completed"})
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "c1"}, goal, %{"note" => "Replies beat posts.", "metric_value" => 120})

    %{conn: conn, agent: agent, goal: goal, run: run}
  end

  test "days that end at the target are shaded green", %{conn: conn, agent: agent, goal: goal, run: run} do
    {:ok, goal} = Goals.update_goal(goal, %{"metric" => %{"name" => "Inbox size", "unit" => "conversations", "target" => 0, "direction" => "down"}})
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "c2"}, goal, %{"metric_value" => 0})

    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, ~s(#goal-metric rect[data-role="target-day"]))
    assert has_element?(view, "#goal-metric-days", "1 day at target")
    assert has_element?(view, "#goal-metric", "Inbox size (conversations)")
    assert has_element?(view, "#goal-metric", "1 reading")
  end

  test "a metric with a start counts down from it", %{conn: conn, agent: agent, goal: goal, run: run} do
    metric = %{"name" => "Inbox size", "target" => 0, "direction" => "down"}
    {:ok, goal} = Goals.update_goal(goal, %{"metric" => metric})

    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    refute has_element?(view, "#goal-metric polyline")

    {:ok, goal} = Goals.update_goal(goal, %{"metric" => Map.put(metric, "start", 2000)})
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, ~s(#goal-metric circle[data-role="start"]))
    assert has_element?(view, "#goal-metric-start", "from 2000")

    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "c3"}, goal, %{"metric_value" => 500})
    goal = Goals.reload(goal)
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-metric-start", "75% of the way")

    {:ok, view, _} = live(conn, "/goals")
    assert render(view) =~ "width: 75%"
    assert render(view) =~ "from 2000, target 0"
    refute has_element?(view, "#goal-metric line[data-role=grid]")

    # A drop of more than 10x (2000 to 150) switches the chart to a log scale with
    # gridlines at the powers of ten.
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "c4"}, goal, %{"metric_value" => 150})
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, ~s(#goal-metric line[data-role="grid"]))
    assert has_element?(view, "#goal-metric text", "100")

    assert {:error, _} = Goals.update_goal(goal, %{"metric" => Map.put(metric, "start", "lots")})
  end

  test "a metric with hold_days counts days in a row at the target", %{conn: conn, agent: agent, goal: goal, run: run} do
    metric = %{"name" => "Inbox size", "target" => 0, "direction" => "down", "start" => 1922}
    {:ok, goal} = Goals.update_goal(goal, %{"metric" => Map.put(metric, "hold_days", 15)})
    assert {:error, _} = Goals.update_goal(goal, %{"metric" => Map.put(metric, "hold_days", 1.5)})

    today = Date.utc_today()

    reading = fn id, value, at ->
      {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: id}, Goals.reload(goal), %{"metric_value" => value})
      Norns.Repo.update_all(where(Norns.Goals.Entry, goal_id: ^goal.id, tool_call_id: ^id), set: [inserted_at: at])
    end

    noon = fn days_ago -> DateTime.new!(Date.add(today, -days_ago), ~T[12:00:00], "Etc/UTC") end

    # Not at 0 yet: the countdown shows.
    reading.("h1", 40, noon.(6))
    goal = Goals.reload(goal)
    assert %{days: 0, today: false} = Goals.hold(goal)
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-metric-hold", "40 to go, then 15 days at 0")
    assert has_element?(view, ~s(#goal-metric-squares span[data-day="to-go"]))
    refute has_element?(view, ~s(#goal-metric-squares span[data-day="held"]))
    {:ok, view, _} = live(conn, "/goals")
    assert has_element?(view, "#goal-#{goal.id}-hold", "40 to go, then 15 days at 0")
    refute render(view) =~ "width: 98%"

    # Two days at 0, then a day above, then 0 for two days (one with no
    # reading, which keeps the day before's), and 0 now.
    reading.("h2", 0, noon.(5))
    reading.("h3", 0, noon.(4))
    reading.("h4", 3, noon.(3))
    reading.("h5", 0, noon.(2))
    reading.("h6", 0, DateTime.utc_now())
    goal = Goals.reload(goal)
    assert %{days: 2, today: true, best: 2, hold_days: 15} = Goals.hold(goal)

    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-metric-hold", "At 0, day 3 of 15")
    assert has_element?(view, ~s(#goal-metric-squares span[data-day="held"]))
    assert has_element?(view, ~s(#goal-metric-squares span[data-day="today"]))

    {:ok, view, _} = live(conn, "/goals")
    assert has_element?(view, "#goal-#{goal.id}-hold", "At 0, day 3 of 15")

    # With a deadline, the chart runs to it: the time left is shaded and
    # counted, and a line marks the last day a 15-day run can start.
    {:ok, goal} = Goals.update_goal(Goals.reload(goal), %{"deadline" => DateTime.add(DateTime.utc_now(), 30 * 86_400 - 60)})
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, ~s(#goal-metric text[data-role="days-left"]), "30 days left")
    assert has_element?(view, ~s(#goal-metric line[data-role="last-start"]))

    reading.("h7", 5, DateTime.utc_now())
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-metric-hold", "2 of 15 days, not at 0 now")
  end

  test "the Agent page lists goals and the goal page shows the work", %{conn: conn, agent: agent, goal: goal, run: run} do
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}")
    assert has_element?(view, ~s(#agent-goals a[href="/agents/#{agent.slug}/goals/#{goal.id}"]), "Reach 1,000 followers")
    assert render(view) =~ "followers: 120 / 1000"

    {:ok, view, html} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert html =~ "Replies beat posts."
    assert html =~ "Follower count is at least 1,000"
    assert has_element?(view, "#goal-milestones", "First 100")
    assert has_element?(view, "#goal-metric polyline")
    refute has_element?(view, ~s(#goal-metric rect[data-role="target-day"]))
    assert has_element?(view, ~s(#goal-log a[href="/runs/#{run.id}"]))
    assert has_element?(view, "#goal-spend", "of $150.00 budget")

    view |> element("#pause-goal") |> render_click()
    assert Goals.get_goal(goal.account_id, goal.id).status == "paused"
    assert has_element?(view, "#resume-goal")
  end

  test "a person approves a milestone awaiting approval", %{conn: conn, agent: agent, goal: goal} do
    [m] = goal.milestones
    Norns.Repo.update!(Ecto.Changeset.change(m, status: "awaiting_approval", evidence: "Post is live"))

    {:ok, view, _} = live(conn, "/agents/#{agent.slug}")
    assert render(view) =~ "1 awaiting your approval"

    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#milestone-#{m.id}", "awaiting approval")
    view |> element("#approve-#{m.id}") |> render_click()
    assert Norns.Repo.reload(m).status == "done"
    assert Norns.Repo.reload(m).approved_by == "dashboard"
  end

  test "a person turns the public page on and off", %{conn: conn, agent: agent, goal: goal} do
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    html = view |> element("#publish-goal") |> render_click()
    path = Goals.public_path(Goals.get_goal(goal.account_id, goal.id))
    assert html =~ path

    view |> element("#unpublish-goal") |> render_click()
    assert Goals.get_goal(goal.account_id, goal.id).public_token == nil
    assert has_element?(view, "#publish-goal")
  end
end
