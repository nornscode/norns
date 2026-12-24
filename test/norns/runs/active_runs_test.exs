defmodule Norns.Runs.ActiveRunsTest do
  @moduledoc """
  The duplicate audit, its reconciliation and the one-active-run index
  (`docs/run-recovery.md`), on disposable fixtures. The index is built
  inside each test's sandbox transaction where a test needs it, so it never
  outlives the test: the released schema does not have it yet.
  """

  use Norns.DataCase, async: false

  alias Norns.Conversations
  alias Norns.Runs
  alias Norns.Runs.{ActiveRuns, Run, RunEvent}
  alias Norns.Subagents.Registry
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)
    %{account: account, subagent: subagent}
  end

  defp conversation(ctx, key) do
    {:ok, c} = Conversations.find_or_create_conversation(ctx.subagent.id, ctx.account.id, key)
    c
  end

  defp run(ctx, conversation, status) do
    {:ok, run} =
      Runs.create_run(%{
        subagent_id: ctx.subagent.id,
        account_id: ctx.account.id,
        conversation_id: conversation && conversation.id,
        trigger_type: "message",
        input: %{"user_message" => "hi"},
        status: status
      })

    {:ok, _} = Runs.append_event(run, %{event_type: "run_started", source: "system"})
    run
  end

  defp snapshot do
    runs = Repo.all(from r in Run, order_by: r.id, select: {r.id, r.status, r.updated_at})
    {runs, Repo.aggregate(RunEvent, :count)}
  end

  defp active_ids(conversation) do
    Repo.all(
      from r in Run,
        where: r.conversation_id == ^conversation.id and r.status in ^ActiveRuns.active_statuses(),
        order_by: r.id,
        select: r.id
    )
  end

  defp types(run_id), do: run_id |> Runs.list_events() |> Enum.map(& &1.event_type)

  defp plan_for(conversation), do: Enum.find(ActiveRuns.audit(), &(&1.conversation_id == conversation.id))

  describe "audit" do
    test "finds conversations with more than one active run and changes nothing", ctx do
      c = conversation(ctx, "dup")
      older = run(ctx, c, "waiting")
      newer = run(ctx, c, "running")
      _done = run(ctx, c, "completed")
      run(ctx, conversation(ctx, "solo"), "running")
      # Rows without a conversation are outside the rule.
      run(ctx, nil, "running")
      run(ctx, nil, "running")

      before = snapshot()
      assert [plan] = ActiveRuns.audit()
      assert ActiveRuns.duplicate_count() == 1
      assert snapshot() == before

      assert plan.conversation_id == c.id
      assert Enum.map(plan.runs, & &1.id) == [older.id, newer.id]
      assert plan.keep == newer.id
      assert plan.end == [older.id]
    end

    test "counts pending runs, and keeps a running or waiting one over them", ctx do
      c = conversation(ctx, "mixed")
      started = run(ctx, c, "waiting")
      stuck = run(ctx, c, "pending")
      assert %{keep: keep, end: ended} = plan_for(c)
      assert {keep, ended} == {started.id, [stuck.id]}

      c2 = conversation(ctx, "all-pending")
      p1 = run(ctx, c2, "pending")
      p2 = run(ctx, c2, "pending")
      assert %{keep: keep2, end: ended2} = plan_for(c2)
      assert {keep2, ended2} == {p2.id, [p1.id]}
    end

    test "keeps the run a live process holds, even when it is the older", ctx do
      LLM.set_responses([
        %{
          content: [%{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Go?"}}],
          stop_reason: "tool_use"
        }
      ])

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")
      {:ok, held_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "hi", conversation_key: "live")
      assert_receive {:waiting_for_user, _}, 5000
      {:ok, pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, "live")
      assert SubagentProcess.get_state(pid).status == :waiting

      c = conversation(ctx, "live")
      stray = run(ctx, c, "running")

      assert %{keep: ^held_id, end: [stray_id]} = plan_for(c)
      assert stray_id == stray.id

      assert {:ok, %{ended: [{^stray_id, :ended}]}} = ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())
      assert active_ids(c) == [held_id]
      assert SubagentProcess.get_state(pid).run_id == held_id
    end
  end

  describe "reconcile" do
    test "applies only plans someone reviewed: it never picks a winner unseen", ctx do
      c = conversation(ctx, "unseen")
      run(ctx, c, "running")
      run(ctx, c, "running")

      before = snapshot()
      assert {:error, :plans_required} = ActiveRuns.reconcile(apply: true)
      assert snapshot() == before
    end

    test "is a dry run unless told to apply", ctx do
      c = conversation(ctx, "dry")
      older = run(ctx, c, "running")
      run(ctx, c, "running")

      before = snapshot()
      assert {:ok, report} = ActiveRuns.reconcile()
      assert report.dry_run?
      assert report.ended == [{older.id, :would_end}]
      assert snapshot() == before
    end

    test "ends every run but one, with one failure event each, and is idempotent", ctx do
      c = conversation(ctx, "apply")
      a = run(ctx, c, "pending")
      b = run(ctx, c, "waiting")
      keep = run(ctx, c, "running")
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")

      assert {:ok, report} = ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())
      refute report.dry_run?
      assert report.ended == [{a.id, :ended}, {b.id, :ended}]
      assert active_ids(c) == [keep.id]

      for loser <- [a, b] do
        loser = Runs.get_run!(loser.id)
        assert loser.status == "failed"
        assert loser.failure_metadata["error_code"] == "orphaned_duplicate"
        assert loser.failure_metadata["kept_run_id"] == keep.id
        assert Enum.count(types(loser.id), &(&1 == "run_failed")) == 1
        loser_id = loser.id
        assert_receive {:error, %{run_id: ^loser_id}}
      end

      assert types(keep.id) == ["run_started"]

      before = snapshot()
      assert {:ok, %{conversations: 0, ended: [], skipped: []}} = ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())
      assert snapshot() == before
      assert ActiveRuns.duplicate_count() == 0
    end

    test "leaves a run ended since the audit alone", ctx do
      c = conversation(ctx, "raced")
      older = run(ctx, c, "running")
      run(ctx, c, "running")
      plans = ActiveRuns.audit()

      # Someone else ends it between the operator's dry run and the apply.
      {:ok, _} = Runs.append_event(older, %{event_type: "run_completed", source: "system", payload: %{"output" => "done"}})
      {:ok, _} = Runs.update_run(older, %{status: "completed", output: "done"})

      assert {:ok, %{ended: [], skipped: [{id, :already_ended}]}} = ActiveRuns.reconcile(apply: true, plans: plans)
      assert id == older.id
      assert Runs.get_run!(older.id).status == "completed"
      refute "run_failed" in types(older.id)
    end

    test "aligns a row whose log already ended instead of writing a second end", ctx do
      c = conversation(ctx, "logged")
      older = run(ctx, c, "running")
      keep = run(ctx, c, "running")
      {:ok, _} = Runs.append_event(older, %{event_type: "run_completed", source: "system", payload: %{"output" => "ok"}})

      assert {:ok, %{aligned: [{id, :row_aligned}], ended: []}} = ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())
      assert id == older.id

      older = Runs.get_run!(older.id)
      assert {older.status, older.output} == {"completed", "ok"}
      assert types(older.id) == ["run_started", "run_completed"]
      assert active_ids(c) == [keep.id]
    end

    test "never keeps a row whose log already ended: the run still under way stays", ctx do
      c = conversation(ctx, "logged-newer")
      unfinished = run(ctx, c, "waiting")
      ended_newer = run(ctx, c, "running")
      {:ok, _} = Runs.append_event(ended_newer, %{event_type: "run_completed", source: "system", payload: %{"output" => "ok"}})

      assert %{align: [aligned_id], keep: keep, end: []} = plan_for(c)
      assert {aligned_id, keep} == {ended_newer.id, unfinished.id}

      assert {:ok, %{aligned: [{^aligned_id, :row_aligned}], ended: [], skipped: []}} =
               ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())

      assert Runs.get_run!(ended_newer.id).status == "completed"
      assert active_ids(c) == [unfinished.id]
      refute "run_failed" in types(unfinished.id)
    end

    test "a plan whose keeper ended after the audit is stale and ends nothing", ctx do
      c = conversation(ctx, "keeper-gone")
      loser = run(ctx, c, "running")
      keeper = run(ctx, c, "running")
      plans = ActiveRuns.audit()
      assert [%{keep: keep_id, end: [loser_id]}] = plans
      assert {keep_id, loser_id} == {keeper.id, loser.id}

      # The keeper finishes between the dry run and the apply.
      {:ok, _} = Runs.end_run(keeper, %{event_type: "run_completed", source: "system", payload: %{"output" => "done"}}, %{status: "completed", output: "done"})

      assert {:ok, %{ended: [], skipped: [{^loser_id, :stale_plan}]}} = ActiveRuns.reconcile(apply: true, plans: plans)
      assert active_ids(c) == [loser.id]
      refute "run_failed" in types(loser.id)
    end

    test "a run a process claimed is not ended under it", ctx do
      c = conversation(ctx, "claimed")
      claimed = run(ctx, c, "running")
      keeper = run(ctx, c, "running")
      plans = ActiveRuns.audit()
      assert [%{keep: keep_id}] = plans
      assert keep_id == keeper.id

      # A process takes the loser up after the audit.
      test = self()
      holder =
        spawn(fn ->
          :ok = Registry.claim_run(claimed.id)
          send(test, :claimed)
          receive do: (:stop -> :ok)
        end)
      assert_receive :claimed

      claimed_id = claimed.id
      assert {:ok, %{ended: [], skipped: [{^claimed_id, :live_owner}]}} = ActiveRuns.reconcile(apply: true, plans: plans)
      refute "run_failed" in types(claimed.id)
      send(holder, :stop)
    end

    test "an apply: that is not a boolean is refused and changes nothing", ctx do
      c = conversation(ctx, "not-boolean")
      run(ctx, c, "running")
      run(ctx, c, "running")
      plans = ActiveRuns.audit()
      before = snapshot()

      for value <- ["false", "true", :dry_run, 1, nil] do
        assert ActiveRuns.reconcile(apply: value, plans: plans) == {:error, {:invalid_apply, value}}
      end

      ExUnit.CaptureIO.capture_io(fn ->
        assert {:error, {:invalid_apply, "false"}} = Norns.Release.reconcile_active_runs(apply: "false", plans: plans)
      end)

      assert snapshot() == before
    end

    test "a keeper that ends between the plan's check and the write leaves its loser alone", ctx do
      c = conversation(ctx, "keeper-races")
      loser = run(ctx, c, "running")
      keeper = run(ctx, c, "running")
      plans = ActiveRuns.audit()
      assert [%{keep: keep_id}] = plans
      assert keep_id == keeper.id

      # Past the plan's own check of the keeper, before the loser's write.
      finish_keeper = fn _run_id, _keep_id ->
        {:ok, _} =
          Runs.end_run(Runs.get_run!(keeper.id), %{event_type: "run_completed", source: "system", payload: %{"output" => "done"}}, %{
            status: "completed",
            output: "done"
          })
      end

      loser_id = loser.id
      assert {:ok, %{ended: [], skipped: [{^loser_id, :stale_plan}]}} =
               ActiveRuns.reconcile(apply: true, plans: plans, before_end: finish_keeper)

      assert active_ids(c) == [loser.id]
      refute "run_failed" in types(loser.id)
    end

    test "touches no terminal row", ctx do
      c = conversation(ctx, "terminal")
      done = for s <- ["completed", "failed", "superseded"], do: run(ctx, c, s)
      run(ctx, c, "running")
      run(ctx, c, "running")

      before = for r <- done, do: {Runs.get_run!(r.id), types(r.id)}
      assert {:ok, %{ended: [_]}} = ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())
      assert (for r <- done, do: {Runs.get_run!(r.id), types(r.id)}) == before
    end
  end

  describe "the index" do
    setup do
      Repo.query!(ActiveRuns.create_index_sql())
      :ok
    end

    test "refuses a second active run as a changeset error the caller can read as busy", ctx do
      c = conversation(ctx, "idx")
      first = run(ctx, c, "running")

      assert {:error, changeset} =
               Runs.create_run(%{
                 subagent_id: ctx.subagent.id,
                 account_id: ctx.account.id,
                 conversation_id: c.id,
                 trigger_type: "message",
                 status: "pending"
               })

      assert ActiveRuns.conflict?(changeset)
      assert active_ids(c) == [first.id]
    end

    test "allows terminal rows beside the active one, and rows without a conversation", ctx do
      c = conversation(ctx, "idx-ok")
      run(ctx, c, "completed")
      run(ctx, c, "failed")
      run(ctx, c, "superseded")
      active = run(ctx, c, "waiting")
      run(ctx, nil, "running")
      run(ctx, nil, "running")

      # Moving between active statuses is not a second run.
      assert {:ok, _} = Runs.update_run(active, %{status: "running"})
      assert {:ok, _} = Runs.update_run(Runs.get_run!(active.id), %{status: "completed"})
      assert run(ctx, c, "pending")
    end

    test "refuses to reactivate a finished run while another is active", ctx do
      c = conversation(ctx, "idx-react")
      done = run(ctx, c, "completed")
      run(ctx, c, "running")

      assert {:error, changeset} = Runs.update_run(done, %{status: "running"})
      assert ActiveRuns.conflict?(changeset)
    end

    test "other changeset errors are not a conflict", ctx do
      assert {:error, changeset} = Runs.create_run(%{subagent_id: ctx.subagent.id, account_id: ctx.account.id, status: "bogus"})
      refute ActiveRuns.conflict?(changeset)
    end
  end

  test "the index cannot be built over duplicates, and can after reconciling", ctx do
    c = conversation(ctx, "build")
    run(ctx, c, "running")
    run(ctx, c, "pending")

    error = assert_raise Postgrex.Error, fn -> Repo.transaction(fn -> Repo.query!(ActiveRuns.create_index_sql()) end) end
    assert error.postgres.code == :unique_violation

    {:ok, _} = ActiveRuns.reconcile(apply: true, plans: ActiveRuns.audit())
    assert %Postgrex.Result{} = Repo.query!(ActiveRuns.create_index_sql())
    refute ActiveRuns.invalid_index?()
  end

  test "the staged migration compiles and is not in the migrations path" do
    path = Path.join(:code.priv_dir(:norns), "repo/staged_migrations/one_active_run_per_conversation.exs")
    assert [{Norns.Repo.Migrations.OneActiveRunPerConversation, _}] = Code.compile_file(path)
    refute File.exists?(Path.join(:code.priv_dir(:norns), "repo/migrations/one_active_run_per_conversation.exs"))
    assert Path.wildcard(Path.join(:code.priv_dir(:norns), "repo/migrations/*one_active_run*")) == []
  end

  describe "release tasks off the running node" do
    test "refuse, write nothing and start nothing (a second VM would resume live runs)", ctx do
      c = conversation(ctx, "offline")
      run(ctx, c, "running")
      run(ctx, c, "running")
      # An orphan that booting the application would resume.
      orphan = run(ctx, conversation(ctx, "orphan"), "waiting")

      offline = fn -> false end
      before = snapshot()

      ExUnit.CaptureIO.capture_io(fn ->
        assert {:error, :not_running_node} = Norns.Release.audit_active_runs(node_check: offline)
        assert {:error, :not_running_node} = Norns.Release.reconcile_active_runs(node_check: offline)

        assert {:error, :not_running_node} =
                 Norns.Release.reconcile_active_runs(apply: true, plans: ActiveRuns.audit(), node_check: offline)
      end)

      assert snapshot() == before
      assert Registry.run_holder(orphan.id) == :error
      assert Registry.lookup(ctx.account.id, ctx.subagent.id, "orphan") == :error
    end
  end

  test "on the running node the audit sees the live holder and keeps it", ctx do
    LLM.set_responses([
      %{content: [%{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Go?"}}], stop_reason: "tool_use"}
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")
    {:ok, held_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "hi", conversation_key: "rel-live")
    assert_receive {:waiting_for_user, _}, 5000
    {:ok, pid} = Registry.lookup(ctx.account.id, ctx.subagent.id, "rel-live")
    assert SubagentProcess.get_state(pid).status == :waiting
    c = conversation(ctx, "rel-live")
    newer = run(ctx, c, "running")

    ExUnit.CaptureIO.capture_io(fn ->
      plans = Norns.Release.audit_active_runs()
      assert [%{keep: ^held_id}] = plans
      assert {:ok, _} = Norns.Release.reconcile_active_runs(apply: true, plans: plans)
    end)

    assert Runs.get_run!(newer.id).status == "failed"
    assert active_ids(c) == [held_id]
    assert SubagentProcess.get_state(pid).run_id == held_id
  end

  test "the release tasks print the audit and refuse to apply without reviewed plans", ctx do
    c = conversation(ctx, "release")
    older = run(ctx, c, "running")
    run(ctx, c, "running")

    output = ExUnit.CaptureIO.capture_io(fn -> send(self(), {:plans, Norns.Release.audit_active_runs()}) end)
    assert output =~ "1 conversation(s) with more than one active run"
    assert_received {:plans, plans}

    ExUnit.CaptureIO.capture_io(fn -> assert {:error, :plans_required} = Norns.Release.reconcile_active_runs(apply: true) end)
    assert Runs.get_run!(older.id).status == "running"

    ExUnit.CaptureIO.capture_io(fn -> assert {:ok, %{ended: [_]}} = Norns.Release.reconcile_active_runs(apply: true, plans: plans) end)
    assert Runs.get_run!(older.id).status == "failed"
  end
end
