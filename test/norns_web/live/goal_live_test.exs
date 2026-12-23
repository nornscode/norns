defmodule NornsWeb.GoalLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Ecto.Query, only: [where: 2]

  alias Norns.{Agents, Goals, Runs}

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account, %{name: "grower"})
    agent = Agents.get_agent(account.id, subagent.agent_id)
    conn = log_in(conn, account)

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

  describe "metric kinds" do
    setup %{goal: goal, run: run} do
      reading = fn goal, id, value, at ->
        {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: id}, Goals.reload(goal), %{"metric_value" => value})
        Norns.Repo.update_all(where(Norns.Goals.Entry, goal_id: ^goal.id, tool_call_id: ^id), set: [inserted_at: at])
        Goals.reload(goal)
      end

      backdate = fn goal, days ->
        at = DateTime.add(DateTime.utc_now(), -days * 86_400)
        Norns.Repo.update_all(where(Norns.Goals.Goal, id: ^goal.id), set: [started_at: at])
        Goals.reload(goal)
      end

      %{reading: reading, backdate: backdate, goal: goal}
    end

    test "the kind is named or worked out" do
      assert Goals.metric_kind(%{"name" => "x"}) == "reach"
      assert Goals.metric_kind(%{"name" => "x", "direction" => "down"}) == "reduce"
      assert Goals.metric_kind(%{"name" => "x", "hold_days" => 15}) == "hold"
      assert Goals.metric_kind(%{"name" => "x", "kind" => "within"}) == "within"
    end

    test "a bad kind, period or hold without days is refused", %{goal: goal} do
      assert {:error, _} = Goals.update_goal(goal, %{"metric" => %{"name" => "x", "kind" => "sometimes"}})
      assert {:error, _} = Goals.update_goal(goal, %{"metric" => %{"name" => "x", "kind" => "rate", "period" => "fortnight"}})
      assert {:error, _} = Goals.update_goal(goal, %{"metric" => %{"name" => "x", "kind" => "hold"}})
    end

    test "pace: days behind or ahead of the line from start to target by the deadline", ctx do
      %{conn: conn, agent: agent, goal: goal, reading: reading, backdate: backdate} = ctx
      deadline = DateTime.add(DateTime.utc_now(), 10 * 86_400)
      {:ok, goal} = Goals.update_goal(goal, %{"deadline" => deadline, "metric" => %{"name" => "Late POs", "target" => 10, "direction" => "down", "start" => 50}})
      goal = backdate.(goal, 10)
      # Half the time gone: the line is at 30. 40 is where it was on day 5.
      goal = reading.(goal, "p1", 40, DateTime.utc_now())

      assert %{kind: "reduce", pace: %{state: :behind}} = Goals.metric_status(goal)
      {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
      assert has_element?(view, "#goal-metric-pace", "5 days behind pace")
      assert has_element?(view, ~s(#goal-metric polyline[data-role="pace"]))

      # 20 is where the line will be on day 15.
      goal = reading.(goal, "p2", 20, DateTime.utc_now())
      {:ok, view, _} = live(conn, "/goals")
      assert has_element?(view, "#goal-#{goal.id}-pace", "5 days ahead of pace")

      # A count that spans ten times or more is paced on a log scale:
      # halfway through, 999 down to 0 is due at about 31.
      {:ok, goal} = Goals.update_goal(goal, %{"metric" => %{"name" => "Late POs", "target" => 0, "direction" => "down", "start" => 999}})
      goal = reading.(goal, "p3", 31, DateTime.utc_now())
      assert %{state: :on} = Goals.metric_status(goal).pace
    end

    test "within: days that stayed inside the limit", ctx do
      %{conn: conn, agent: agent, goal: goal, reading: reading} = ctx
      {:ok, goal} = Goals.update_goal(goal, %{"metric" => %{"name" => "Reply hours", "kind" => "within", "target" => 2, "direction" => "down"}})
      today = Date.utc_today()
      noon = fn ago -> DateTime.new!(Date.add(today, -ago), ~T[12:00:00], "Etc/UTC") end
      goal = reading.(goal, "w1", 1, noon.(3))
      goal = reading.(goal, "w2", 5, noon.(2))
      goal = reading.(goal, "w3", 1.5, noon.(1))
      goal = reading.(goal, "w4", 1, DateTime.utc_now())

      assert %{days: 3, ok: 2, today: true} = Goals.within(goal)
      {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
      assert has_element?(view, "#goal-metric-within", "2 of 3 days within")
      assert has_element?(view, ~s(#goal-metric-squares span[data-day="missed"]))
      {:ok, view, _} = live(conn, "/goals")
      assert has_element?(view, "#goal-#{goal.id}-within", "2 of 3 days within")
    end

    test "rate: a count per week against the target", ctx do
      %{conn: conn, agent: agent, goal: goal, reading: reading} = ctx
      {:ok, goal} = Goals.update_goal(goal, %{"metric" => %{"name" => "Agents still running", "kind" => "rate", "period" => "week", "target" => 5}})
      goal = reading.(goal, "r1", 6, DateTime.add(DateTime.utc_now(), -8 * 86_400))
      goal = reading.(goal, "r2", 3, DateTime.utc_now())

      assert [%{met: true}, %{met: false, value: 3.0}] = Goals.periods(goal)
      {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
      assert has_element?(view, "#goal-metric-rate", "3 of 5 this week · 1 of 1 weeks met")
      assert has_element?(view, ~s(#goal-metric rect[data-role="period"]))
      {:ok, view, _} = live(conn, "/goals")
      assert has_element?(view, "#goal-#{goal.id}-rate", "3 of 5 this week")
    end

    test "a goal past 90 days draws a point a week", ctx do
      %{conn: conn, agent: agent, goal: goal, reading: reading, backdate: backdate} = ctx
      goal = backdate.(goal, 120)
      goal = Enum.reduce(0..119, goal, fn d, g -> reading.(g, "d#{d}", d, DateTime.add(DateTime.utc_now(), -(119 - d) * 86_400)) end)

      {:ok, _view, html} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
      dots = Regex.scan(~r/<circle[^>]*class="fill-blue-500"/, html) |> length()
      assert dots in 15..20
    end
  end

  test "the Agent page lists goals and the goal page shows the work", %{conn: conn, agent: agent, goal: goal, run: run} do
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}")
    assert has_element?(view, ~s(#agent-goals a[href="/agents/#{agent.slug}/goals/#{goal.id}"]), "Reach 1,000 followers")
    assert render(view) =~ "followers: 120 / 1000"

    {:ok, view, html} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-internal:not([open]) #goal-note", "Replies beat posts.")
    assert html =~ "Follower count is at least 1,000"
    assert has_element?(view, "#goal-milestones", "First 100")
    assert has_element?(view, "#goal-metric polyline")
    refute has_element?(view, ~s(#goal-metric rect[data-role="target-day"]))
    assert has_element?(view, ~s|#goal-internal:not([open]) #goal-log a[href="/runs/#{run.id}"]|)
    assert has_element?(view, "#goal-spend", "of $150.00 budget")

    view |> element("#pause-goal") |> render_click()
    assert Goals.get_goal(goal.account_id, goal.id).status == "paused"
    assert has_element?(view, "#resume-goal")
  end

  test "the latest progress report shows at the top, as markdown", %{conn: conn, agent: agent, goal: goal, run: run} do
    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-report", "No progress report yet")

    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "r1"}, goal, %{"report" => "Old news."})
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "r2"}, goal, %{"report" => "Fixed 2.\n\nWaiting on you: [PR 9](https://github.com/o/r/pull/9)"})

    {:ok, view, _} = live(conn, "/agents/#{agent.slug}/goals/#{goal.id}")
    assert has_element?(view, "#goal-report", "Fixed 2.")
    assert has_element?(view, ~s(#goal-report a[href="https://github.com/o/r/pull/9"]), "PR 9")
    refute has_element?(view, "#goal-report", "Old news.")
    assert {:ok, %{"report" => "Fixed 2." <> _}} = Goals.tool_read(goal)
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
