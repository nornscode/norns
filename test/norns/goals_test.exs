defmodule Norns.GoalsTest do
  use Norns.DataCase, async: false

  alias Norns.{Goals, Repo, Runs}
  alias Norns.Goals.{Entry, Goal}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)
    %{account: account, subagent: subagent}
  end

  defp goal_attrs(extra \\ %{}) do
    Map.merge(
      %{
        "title" => "Reach 1,000 followers",
        "target" => "The account has 1,000 followers by the deadline.",
        "done_when" => ["Follower count is at least 1,000"],
        "metric" => %{"name" => "followers", "target" => 1000, "direction" => "up"},
        "deadline" => DateTime.utc_now() |> DateTime.add(30 * 86_400) |> DateTime.to_iso8601(),
        "budget_usd" => 150,
        "milestones" => [
          %{"title" => "First 100", "check" => "followers >= 100"},
          %{"title" => "First 500", "check" => "followers >= 500"}
        ]
      },
      extra
    )
  end

  defp make_run(account, subagent) do
    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        subagent_id: subagent.id,
        trigger_type: "message",
        status: "running",
        input: %{"user_message" => "go"}
      })

    run
  end

  test "a new progress report fires goal.report for other Agents to pass on", %{account: a, subagent: s} do
    {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs(), "anson")
    helper = create_subagent(a, %{name: "assistant"})

    {:ok, trigger} =
      Norns.Triggers.create_trigger(%{
        account_id: a.id,
        subagent_id: helper.id,
        name: "goal reports",
        kind: "event",
        event: "goal.report",
        message: "Goal update for the owner."
      })

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{helper.id}")
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "passed on"}], stop_reason: "end_turn"}])

    run = make_run(a, s)
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "r1"}, goal, %{"report" => "Up to 120. Waiting on you: PR 9.", "metric_value" => 120})

    assert_receive {:completed, _}, 5000
    [fired] = Runs.list_runs(helper.id)
    assert fired.trigger_type == "event"
    msg = fired.input["user_message"]
    assert msg =~ "Goal update for the owner."
    assert msg =~ "Up to 120. Waiting on you: PR 9."
    assert msg =~ "/goals/#{goal.id}"
    assert Norns.Triggers.get_trigger(a.id, trigger.id).last_fired_at

    # A note alone fires nothing.
    {:ok, _} = Goals.tool_update(%{run: run, tool_call_id: "n1"}, goal, %{"note" => "quiet"})
    assert length(Runs.list_runs(helper.id)) == 1
  end

  describe "create_goal/4" do
    test "sets a goal with its milestones and logs it", %{account: a, subagent: s} do
      assert {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs(), "anson")
      assert goal.status == "active"
      assert goal.agent_id == s.agent_id
      assert Enum.map(goal.milestones, & &1.title) == ["First 100", "First 500"]
      assert [%Entry{kind: "created", by: "anson"}] = Goals.entries(goal)
    end

    test "allows one open goal per subagent", %{account: a, subagent: s} do
      {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs())
      assert {:error, %Ecto.Changeset{} = cs} = Goals.create_goal(a.id, s, goal_attrs())
      assert Goals.changeset_message(cs) =~ "already has an open goal"

      {:ok, _} = Goals.update_goal(goal, %{"status" => "abandoned"})
      assert {:ok, _} = Goals.create_goal(a.id, s, goal_attrs())
    end

    test "refuses a bad metric or a missing target", %{account: a, subagent: s} do
      assert {:error, cs} = Goals.create_goal(a.id, s, goal_attrs(%{"metric" => %{"direction" => "sideways"}}))
      assert Goals.changeset_message(cs) =~ "metric"
      assert {:error, cs} = Goals.create_goal(a.id, s, goal_attrs(%{"target" => nil}))
      assert Goals.changeset_message(cs) =~ "target"
    end

    test "takes a metric sent as JSON text", %{account: a, subagent: s} do
      {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs())
      text = ~s({"name":"Inbox size","unit":"conversations","target":0,"direction":"down"})
      assert {:ok, goal} = Goals.update_goal(goal, %{"metric" => text})
      assert goal.metric["name"] == "Inbox size"
      assert goal.metric["direction"] == "down"
    end

    test "new runs of the subagent carry the active goal", %{account: a, subagent: s} do
      before = make_run(a, s)
      {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs())
      run = make_run(a, s)

      assert before.goal_id == nil
      assert run.goal_id == goal.id

      {:ok, _} = Goals.update_goal(goal, %{"status" => "paused"})
      assert make_run(a, s).goal_id == nil
    end
  end

  describe "the subagent's writes" do
    setup %{account: a, subagent: s} do
      {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs())
      %{goal: goal, run: make_run(a, s)}
    end

    test "goal_update writes the note and a metric reading, once per call", %{goal: g, run: r} do
      ctx = %{run: r, tool_call_id: "call_1"}
      args = %{"note" => "Posted 3 threads; replies work better than posts.", "metric_value" => 42}

      assert {:ok, desc} = Goals.tool_update(ctx, g, args)
      assert desc["status_note"] =~ "replies work better"
      assert desc["metric"]["value"] == 42.0
      assert desc["note_version"] == 1

      # A replay of the same call changes nothing.
      assert {:ok, %{"already_applied" => true}} = Goals.tool_update(ctx, g, args)
      assert length(Goals.entries(g, kind: "note")) == 1
      assert [%{value: 42.0}] = Goals.metric_series(g)

      {:ok, _} = Goals.tool_update(%{ctx | tool_call_id: "call_2"}, g, %{"metric_value" => "57"})
      assert Enum.map(Goals.metric_series(g), & &1.value) == [42.0, 57.0]
    end

    test "a child launched by a goal's run works on that goal", %{account: a, goal: g, run: r} do
      helper = create_subagent(a, %{name: "helper"})
      {:ok, child} = Runs.create_run(%{account_id: a.id, subagent_id: helper.id, trigger_type: "message", status: "running", parent_run_id: r.id})
      assert child.goal_id == g.id
    end

    test "a metric that measures something new drops the old readings", %{goal: g, run: r} do
      {:ok, _} = Goals.tool_update(%{run: r, tool_call_id: "c1"}, g, %{"metric_value" => 3})

      # Same measure, new target: readings stay.
      {:ok, g} = Goals.update_goal(g, %{"metric" => %{"name" => "followers", "target" => 2000, "direction" => "up"}})
      assert [%{value: 3.0}] = Goals.metric_series(g)
      assert g.metric_value == 3.0

      {:ok, g} = Goals.update_goal(g, %{"metric" => %{"name" => "inbox size", "target" => 0, "direction" => "down"}})
      assert Goals.metric_series(g) == []
      assert g.metric_value == nil
      assert %{data: %{"metric_reset" => true}} = hd(Goals.entries(g, kind: "edit"))

      {:ok, _} = Goals.tool_update(%{run: r, tool_call_id: "c2"}, g, %{"metric_value" => 12})
      assert [%{value: 12.0}] = Goals.metric_series(g)
    end

    test "target_days: the days whose last reading met the target, in the goal's zone", %{goal: g, run: r} do
      {:ok, g} =
        Goals.update_goal(g, %{"metric" => %{"name" => "inbox size", "target" => 0, "direction" => "down"}, "review_timezone" => "America/Toronto"})

      # Toronto is UTC-5 in winter. Day 1 ends at zero; day 2 hits zero then
      # gets mail; day 3 (00:30 UTC on the 4th = 19:30 on the 3rd) ends at zero.
      readings = [
        {"2026-12-01T15:00:00Z", 40},
        {"2026-12-02T02:00:00Z", 0},
        {"2026-12-02T18:00:00Z", 0},
        {"2026-12-02T23:00:00Z", 4},
        {"2026-12-03T20:00:00Z", 2},
        {"2026-12-04T00:30:00Z", 0}
      ]

      for {{at, v}, i} <- Enum.with_index(readings) do
        {:ok, _} = Goals.tool_update(%{run: r, tool_call_id: "t#{i}"}, g, %{"metric_value" => v})
        {:ok, at, 0} = DateTime.from_iso8601(at)
        Repo.update_all(from(e in Entry, where: e.goal_id == ^g.id and e.kind == "metric" and e.tool_call_id == ^"t#{i}"), set: [inserted_at: at])
      end

      days = Goals.target_days(g)
      assert Enum.map(days, & &1.date) == [~D[2026-12-01], ~D[2026-12-03]]
      assert DateTime.compare(hd(days).from, ~U[2026-12-01 05:00:00Z]) == :eq
      assert DateTime.compare(hd(days).to, ~U[2026-12-02 05:00:00Z]) == :eq
    end

    test "goal_update changes the plan, but only pending milestones", %{goal: g, run: r} do
      [first, second] = g.milestones

      {:ok, desc} =
        Goals.tool_update(%{run: r, tool_call_id: "c1"}, g, %{
          "add_milestones" => [%{"title" => "First 250", "check" => "followers >= 250"}],
          "drop_milestones" => [second.id]
        })

      assert Enum.map(desc["milestones"], & &1["title"]) == ["First 100", "First 250"]

      {:ok, _} = Goals.tool_complete_milestone(%{run: r, tool_call_id: "c2"}, g, %{"milestone_id" => first.id, "evidence" => "112 followers"})

      assert {:error, "only pending" <> _} =
               Goals.tool_update(%{run: r, tool_call_id: "c3"}, g, %{"drop_milestones" => [first.id]})
    end

    test "the subagent cannot abandon its goal or mark it done early", %{goal: g, run: r} do
      ctx = %{run: r, tool_call_id: "c1"}
      assert {:error, "status can only" <> _} = Goals.tool_update(ctx, g, %{"status" => "abandoned"})
      assert {:error, "2 milestone(s) still pending" <> _} = Goals.tool_update(ctx, g, %{"status" => "done"})
      assert {:error, "nothing to update" <> _} = Goals.tool_update(ctx, g, %{})
    end

    test "milestone_complete needs evidence, and done is done", %{goal: g, run: r} do
      [first, second] = g.milestones

      assert {:error, "evidence is required" <> _} =
               Goals.tool_complete_milestone(%{run: r, tool_call_id: "c1"}, g, %{"milestone_id" => first.id})

      {:ok, res} =
        Goals.tool_complete_milestone(%{run: r, tool_call_id: "c2"}, g, %{"milestone_id" => first.id, "evidence" => "103 followers on Dec 20"})

      assert res["milestone"]["status"] == "done"
      assert res["pending_milestones"] == 1
      assert Repo.reload(hd(Goals.reload(g).milestones)).completed_by_run_id == r.id

      assert {:error, "milestone " <> _} =
               Goals.tool_complete_milestone(%{run: r, tool_call_id: "c3"}, g, %{"milestone_id" => first.id, "evidence" => "again"})

      {:ok, _} = Goals.tool_complete_milestone(%{run: r, tool_call_id: "c4"}, g, %{"milestone_id" => second.id, "evidence" => "510"})
      {:ok, desc} = Goals.tool_update(%{run: r, tool_call_id: "c5"}, g, %{"status" => "done", "note" => "Done."})
      assert desc["status"] == "done"
      assert Repo.get!(Goal, g.id).finished_at
    end

    test "a paused goal takes no writes", %{goal: g, run: r} do
      {:ok, g} = Goals.update_goal(g, %{"status" => "paused"}, "anson")
      assert {:error, "the goal is paused" <> _} = Goals.tool_update(%{run: r, tool_call_id: "c"}, g, %{"note" => "x"})
    end
  end

  describe "update_goal/3 by people" do
    test "logs status, note and field changes", %{account: a, subagent: s} do
      {:ok, g} = Goals.create_goal(a.id, s, goal_attrs())
      {:ok, g} = Goals.update_goal(g, %{"budget_usd" => 200, "status" => "paused", "status_note" => "Holding over the holidays."}, "anson")

      assert g.note_version == 1
      kinds = g |> Goals.entries() |> Enum.map(& &1.kind) |> Enum.sort()
      assert kinds == ["created", "edit", "note", "status"]
    end
  end

  describe "in a run" do
    defp tool_use(id, name, input) do
      %{content: [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}], stop_reason: "tool_use"}
    end

    defp tool_names(task), do: Enum.map(task.tools, &(&1[:name] || &1["name"]))

    defp await_completion do
      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not finish")
      end
    end

    defp last_llm_task(acc) do
      receive do
        {:llm_task, task} -> last_llm_task(task)
      after
        0 -> acc
      end
    end

    setup %{account: a} do
      {:ok, worker} = Norns.TestWorker.start_link(account: a.id, name: nil, tools: [], observer: self())
      on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)
      :ok
    end

    test "without a goal the goal built-ins are not offered and the envelope has none", %{account: a, subagent: s} do
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "hi"}], stop_reason: "end_turn"}])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: s.id, account_id: a.id)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{s.id}")
      {:ok, _} = SubagentProcess.send_message(pid, "hello")

      assert_receive {:llm_task, task}, 5000
      assert task.goal == nil
      names = tool_names(task)
      assert "history_search" in names
      refute "goal_update" in names
      await_completion()
    end

    test "with a goal the run reads it, writes a note and completes a milestone", %{account: a, subagent: s} do
      {:ok, goal} = Goals.create_goal(a.id, s, goal_attrs())
      [first | _] = goal.milestones

      LLM.set_responses([
        tool_use("c_read", "goal_read", %{}),
        tool_use("c_up", "goal_update", %{"note" => "Day 1: 104 followers.", "metric_value" => 104}),
        tool_use("c_ms", "milestone_complete", %{"milestone_id" => first.id, "evidence" => "Profile shows 104 followers"}),
        %{content: [%{"type" => "text", "text" => "Updated."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: s.id, account_id: a.id)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{s.id}")
      {:ok, run_id} = SubagentProcess.send_message(pid, "daily check")

      assert_receive {:llm_task, task}, 5000
      assert task.goal["id"] == goal.id
      assert task.goal["title"] == "Reach 1,000 followers"
      assert "goal_update" in tool_names(task)
      await_completion()

      assert Runs.get_run!(run_id).goal_id == goal.id

      results = run_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == "tool_result"))
      assert Enum.all?(results, &(&1.payload["is_error"] == false))

      goal = Goals.reload(goal)
      assert goal.status_note == "Day 1: 104 followers."
      assert goal.metric_value == 104.0
      assert hd(goal.milestones).status == "done"
      assert Enum.all?(Goals.entries(goal, kind: ["note", "metric", "milestone"]), &(&1.run_id == run_id))

      # Later steps' envelopes show the change.
      last = last_llm_task(nil)
      assert last.goal["status_note"] == "Day 1: 104 followers."
      assert Enum.find(last.goal["milestones"], &(&1["id"] == first.id))["status"] == "done"
    end
  end
end

defmodule Norns.GoalsHorizonTest do
  use Norns.DataCase, async: false

  alias Norns.{Goals, Repo, Runs, Triggers}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)

    {:ok, goal} =
      Goals.create_goal(account.id, subagent, %{
        "title" => "Grow",
        "target" => "More followers",
        "metric" => %{"name" => "followers"},
        "budget_usd" => 1
      })

    %{account: account, subagent: subagent, goal: goal}
  end

  # Spend on a goal run: one llm_response worth `usd` at Sonnet 5.5 output rates ($10/M).
  defp spend(account, subagent, usd) do
    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "schedule", status: "completed"})

    Repo.insert!(%Norns.Runs.RunEvent{
      account_id: account.id,
      run_id: run.id,
      sequence: 1,
      event_type: "llm_response",
      payload: %{"model" => "claude-sonnet-5-5", "step" => 1, "usage" => %{"input_tokens" => 0, "output_tokens" => round(usd * 100_000)}}
    })

    run
  end

  test "budget warnings at 50% and 80%, once each, then over", %{account: a, subagent: s, goal: g} do
    spend(a, s, 0.55)
    assert :ok = Goals.check_budget(g.id)
    assert :ok = Goals.check_budget(g.id)
    spend(a, s, 0.30)
    assert :ok = Goals.check_budget(g.id)

    thresholds = g |> Goals.entries(kind: "budget") |> Enum.map(& &1.data["threshold"]) |> Enum.sort()
    assert thresholds == [50, 80]

    spend(a, s, 0.20)
    assert {:over, %{spent: spent}} = Goals.check_budget(g.id)
    assert Decimal.compare(spent, Decimal.new(1)) == :gt
  end

  test "a run over its goal's budget fails and the goal pauses", %{account: a, subagent: s, goal: g} do
    spend(a, s, 1.5)
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "should not run"}], stop_reason: "end_turn"}])

    {:ok, pid} = SubagentProcess.start_link(subagent_id: s.id, account_id: a.id)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{s.id}")
    {:ok, run_id} = SubagentProcess.send_message(pid, "daily run")

    receive do
      {:error, _} -> :ok
      {:completed, _} -> flunk("run should have failed")
    after
      5000 -> flunk("run did not finish")
    end

    run = Runs.get_run!(run_id)
    assert run.status == "failed"
    assert run.failure_metadata["error_code"] == "budget_exceeded" or inspect(run.failure_metadata) =~ "budget"

    wait_until(fn -> Goals.get_goal(a.id, g.id).status == "paused" end)
    assert Goals.trigger_start(s.id) == :skip
  end

  test "scheduled runs of a goal start fresh; a paused goal holds them", %{account: a, subagent: s, goal: g} do
    {:ok, trigger} =
      Triggers.create_trigger(%{account_id: a.id, subagent_id: s.id, name: "daily", cron: "0 9 * * *", message: "daily run", conversation_key: "standing"})

    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])
    {:ok, run_id} = Triggers.fire(trigger)
    run = Runs.get_run!(run_id) |> Repo.preload(:conversation)
    assert run.goal_id == g.id
    assert run.conversation.key =~ "goal-#{g.id}-"

    {:ok, _} = Goals.update_goal(g, %{"fresh_runs" => false})
    wait_until(fn -> Runs.get_run!(run_id).status == "completed" end)
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])
    {:ok, run2} = Triggers.fire(trigger)
    assert (Runs.get_run!(run2) |> Repo.preload(:conversation)).conversation.key == "standing"
    wait_until(fn -> Runs.get_run!(run2).status == "completed" end)

    {:ok, _} = Goals.update_goal(Goals.reload(g), %{"status" => "paused"})
    assert {:error, :goal_paused} = Triggers.fire(trigger)
  end

  test "goals past their deadline are missed", %{account: a, subagent: s, goal: g} do
    {:ok, _} = Goals.update_goal(g, %{"deadline" => DateTime.add(DateTime.utc_now(), -60)})
    other = create_subagent(a, %{name: "other"})
    {:ok, future} = Goals.create_goal(a.id, other, %{"title" => "Later", "target" => "x", "deadline" => DateTime.add(DateTime.utc_now(), 86_400)})

    assert Goals.expire_due() == 1
    assert Goals.get_goal(a.id, g.id).status == "missed"
    assert Goals.get_goal(a.id, future.id).status == "active"
    assert Goals.get_goal(a.id, g.id).finished_at
    _ = s
  end

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(50) && wait_until(fun, tries - 1)
    end
  end
end

defmodule Norns.GoalsChecksTest do
  use Norns.DataCase, async: false

  alias Norns.{Goals, Repo, Runs}
  alias Norns.Triggers.Trigger
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    worker = create_subagent(account, %{name: "grower"})
    checker = create_subagent(account, %{name: "judge", agent_id: worker.agent_id})

    {:ok, goal} =
      Goals.create_goal(account.id, worker, %{
        "title" => "Grow",
        "target" => "More followers",
        "checker" => "judge",
        "milestones" => [
          %{"title" => "First 100", "check" => "followers >= 100"},
          %{"title" => "Launch post", "check" => "posted", "needs_approval" => true}
        ]
      })

    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: worker.id, trigger_type: "schedule", status: "running"})
    %{account: account, worker: worker, checker: checker, goal: goal, run: run}
  end

  defp wait_until(fun, tries \\ 60) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(50) && wait_until(fun, tries - 1)
    end
  end

  test "a checker must be a subagent of the same Agent", %{account: a, worker: w} do
    {:ok, other} = Norns.Agents.create_agent(a.id, %{"slug" => "other", "name" => "Other"})
    create_subagent(a, %{name: "outsider", agent_id: other.id})
    {:ok, g} = Goals.create_goal(a.id, create_subagent(a, %{name: "w2", agent_id: w.agent_id}), %{"title" => "t", "target" => "t"})
    assert {:error, "checker \"outsider\" is not" <> _} = Goals.update_goal(g, %{"checker" => "outsider"})
  end

  test "with a checker, a completed milestone waits for the verdict, and a fail sends it back",
       %{worker: w, checker: c, goal: g, run: r} do
    [first, _] = g.milestones

    # The checker's run: it fails the milestone first.
    LLM.set_responses([
      %{content: [%{"type" => "tool_use", "id" => "v1", "name" => "milestone_verdict",
                    "input" => %{"milestone_id" => first.id, "pass" => false, "reason" => "Profile shows 87, not 100"}}], stop_reason: "tool_use"},
      %{content: [%{"type" => "text", "text" => "Failed it."}], stop_reason: "end_turn"}
    ])

    {:ok, res} = Goals.tool_complete_milestone(%{run: r, tool_call_id: "c1"}, g, %{"milestone_id" => first.id, "evidence" => "100 followers"})
    assert res["milestone"]["status"] == "checking"
    assert res["next"] =~ "checker"

    wait_until(fn -> Repo.reload(first).status == "pending" end)
    m = Repo.reload(first)
    assert m.check_result == "Profile shows 87, not 100"

    check_run = Repo.one(from r in Norns.Runs.Run, where: r.subagent_id == ^c.id)
    assert check_run.origin["kind"] == "goal_check"
    assert check_run.origin["milestone_id"] == first.id
    assert [%{kind: "check", data: %{"pass" => false}}] = Goals.entries(g, kind: "check")
    assert Goals.envelope(Goals.reload(g))["milestones"] |> hd() |> Map.get("check_result") =~ "87"
    _ = w
  end

  test "a pass on a milestone that needs approval waits for a person", %{goal: g, run: r, checker: c} do
    [_, launch] = g.milestones
    Repo.update!(Ecto.Changeset.change(launch, status: "checking"))

    assert {:ok, %{"recorded" => "pass"}} =
             Goals.tool_verdict(%{run: r, tool_call_id: "v"}, c.id, %{"milestone_id" => launch.id, "pass" => true, "reason" => "Post is live"})

    assert Repo.reload(launch).status == "awaiting_approval"
    assert {:error, "2 milestone(s)" <> _} = Goals.tool_update(%{run: r, tool_call_id: "d"}, g, %{"status" => "done"})

    {:ok, g} = Goals.decide_milestone(g, launch.id, false, "anson", "Tone it down")
    assert Repo.reload(launch).status == "pending"
    assert Repo.reload(launch).check_result == "Tone it down"

    Repo.update!(Ecto.Changeset.change(Repo.reload(launch), status: "awaiting_approval"))
    {:ok, _} = Goals.decide_milestone(g, launch.id, true, "anson")
    assert %{status: "done", approved_by: "anson"} = Repo.reload(launch)
  end

  test "only the goal's checker can give a verdict, and only on a milestone being checked", %{goal: g, run: r, worker: w, checker: c} do
    [first, _] = g.milestones
    assert {:error, "no milestone" <> _} = Goals.tool_verdict(%{run: r, tool_call_id: "x"}, w.id, %{"milestone_id" => first.id, "pass" => true, "reason" => "ok"})
    assert {:error, "milestone " <> _} = Goals.tool_verdict(%{run: r, tool_call_id: "y"}, c.id, %{"milestone_id" => first.id, "pass" => true, "reason" => "ok"})
    assert Goals.checker?(c.id)
    refute Goals.checker?(w.id)
  end

  test "a review schedule is a trigger kept in step with the goal", %{account: a, goal: g, run: r} do
    {:ok, g} = Goals.update_goal(g, %{"review_cron" => "0 9 * * 1", "review_timezone" => "America/Toronto"})
    t = Repo.get!(Trigger, g.review_trigger_id)
    assert t.cron == "0 9 * * 1" and t.timezone == "America/Toronto" and t.enabled
    assert t.message =~ "goal_update with a review"

    {:ok, g} = Goals.update_goal(g, %{"status" => "paused"})
    refute Repo.get!(Trigger, g.review_trigger_id).enabled

    {:ok, g} = Goals.update_goal(g, %{"status" => "active"})
    {:ok, _} = Goals.tool_update(%{run: r, tool_call_id: "rv"}, g, %{"review" => "Replies work; threads don't."})
    assert [%{kind: "review"}] = Goals.entries(g, kind: "review")

    {:ok, g} = Goals.update_goal(g, %{"review_cron" => nil})
    assert g.review_trigger_id == nil
    assert Repo.aggregate(Trigger, :count) == 0
    assert {:error, msg} = Goals.update_goal(g, %{"review_cron" => "nope"})
    assert Goals.changeset_message(msg) =~ "cron"
    _ = a
  end

  test "the checker is offered milestone_verdict, the worker is not", %{account: a, worker: w, checker: c} do
    {:ok, tw} = Norns.TestWorker.start_link(account: a.id, name: nil, tools: [], observer: self())
    on_exit(fn -> try do GenServer.stop(tw) catch :exit, _ -> :ok end end)
    names = fn task -> Enum.map(task.tools, &(&1[:name] || &1["name"])) end

    for {sub, expect, refuse} <- [{c, "milestone_verdict", "goal_update"}, {w, "goal_update", "milestone_verdict"}] do
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "hi"}], stop_reason: "end_turn"}])
      {:ok, pid} = SubagentProcess.start_link(subagent_id: sub.id, account_id: a.id)
      {:ok, _} = SubagentProcess.send_message(pid, "hello")
      assert_receive {:llm_task, task}, 5000
      assert expect in names.(task)
      refute refuse in names.(task)
      Process.sleep(100)
    end
  end
end
