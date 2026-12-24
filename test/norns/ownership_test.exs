defmodule Norns.OwnershipTest do
  @moduledoc """
  Account and Agent ownership of hooks and triggers at creation, dispatch
  and recovery (docs/reliability.md, guarantee 6). Rows whose account does
  not own their subagent are written directly, the way older data or a
  stray write could leave them; nothing may dispatch on them.
  """

  use Norns.DataCase, async: false

  alias Norns.{Agents, Events, Hooks, Runs, Triggers}
  alias Norns.Agents.{Definition, Grants}
  alias Norns.Events.{Delivery, Event}
  alias Norns.Hooks.Hook
  alias Norns.Runs.Fork
  alias Norns.Subagents.Registry
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Triggers.Trigger
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    elsewhere = create_account()
    %{account: account, own: create_subagent(account), victim: create_subagent(elsewhere), elsewhere: elsewhere}
  end

  # Older data, or a write around the changesets, can hold a row whose account
  # does not own its subagent. Postgres refuses such a write now; deferring the
  # check inside the test's own (rolled back) transaction writes one anyway.
  defp allow_legacy_rows do
    Repo.query!("SET CONSTRAINTS hooks_subagent_account_fkey, triggers_subagent_account_fkey DEFERRED")
  end

  defp legacy_hook!(account, subagent) do
    allow_legacy_rows()
    token = "legacy-#{System.unique_integer([:positive])}"
    Repo.insert!(%Hook{account_id: account.id, subagent_id: subagent.id, name: "legacy", token: token, token_hash: Hook.hash(token)})
  end

  defp minute, do: %{DateTime.utc_now() | second: 0, microsecond: {0, 6}}

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  defp mismatched_trigger(account, victim, attrs \\ %{}) do
    allow_legacy_rows()

    Repo.insert!(
      struct(
        %Trigger{account_id: account.id, subagent_id: victim.id, name: "legacy-#{System.unique_integer([:positive])}", cron: "* * * * *", message: "go"},
        attrs
      )
    )
  end

  defp errors_on(cs), do: Ecto.Changeset.traverse_errors(cs, fn {msg, _} -> msg end)

  defp runs_in(subagent), do: Runs.list_runs(subagent.id)

  describe "creation and update" do
    test "a hook or trigger cannot be moved into another account by update", %{account: account, own: own, elsewhere: elsewhere} do
      {:ok, hook} = Hooks.create_hook(%{account_id: account.id, subagent_id: own.id, name: "h"})
      assert {:error, cs} = Hooks.update_hook(hook, %{account_id: elsewhere.id})
      assert %{subagent_id: _} = errors_on(cs)

      {:ok, trigger} = Triggers.create_trigger(%{account_id: account.id, subagent_id: own.id, name: "t", cron: "* * * * *", message: "go"})
      assert {:error, cs} = Triggers.update_trigger(trigger, %{account_id: elsewhere.id})
      assert %{subagent_id: _} = errors_on(cs)

      assert Repo.reload!(hook).account_id == account.id
      assert Repo.reload!(trigger).account_id == account.id
    end

    test "a trigger cannot be pointed at another account's subagent", %{account: account, own: own, victim: victim} do
      assert {:error, cs} = Triggers.create_trigger(%{account_id: account.id, subagent_id: victim.id, name: "t", cron: "* * * * *", message: "go"})
      assert %{subagent_id: ["does not exist"]} = errors_on(cs)

      {:ok, trigger} = Triggers.create_trigger(%{account_id: account.id, subagent_id: own.id, name: "t2", cron: "* * * * *", message: "go"})
      assert {:error, cs} = Triggers.update_trigger(trigger, %{subagent_id: victim.id})
      assert %{subagent_id: ["does not exist"]} = errors_on(cs)
    end

    test "Postgres refuses a row whose account does not own its subagent", %{account: account, victim: victim} do
      assert_raise Ecto.ConstraintError, ~r/triggers_subagent_account_fkey/, fn ->
        Repo.insert!(%Trigger{account_id: account.id, subagent_id: victim.id, name: "t", cron: "* * * * *", message: "go"})
      end
    end

    test "the same owner still updates freely", %{account: account, own: own} do
      {:ok, hook} = Hooks.create_hook(%{account_id: account.id, subagent_id: own.id, name: "h"})
      assert {:ok, %{name: "renamed"}} = Hooks.update_hook(hook, %{account_id: account.id, name: "renamed"})
    end
  end

  describe "dispatch from a row whose account does not own its subagent" do
    test "the scheduler fires neither a schedule nor a one-time trigger", %{account: account, victim: victim} do
      schedule = mismatched_trigger(account, victim)
      once = mismatched_trigger(account, victim, %{kind: "once", cron: nil, fire_at: DateTime.add(DateTime.utc_now(), -60)})

      assert {0, _} = Triggers.fire_due(minute())
      assert runs_in(victim) == []
      assert Repo.reload!(schedule).last_fired_at == nil
      assert Repo.reload!(once).last_fired_at == nil
    end

    test "firing by hand refuses it", %{account: account, victim: victim} do
      trigger = mismatched_trigger(account, victim)
      assert {:error, :not_found} = Triggers.fire(trigger)
      assert runs_in(victim) == []
    end

    test "an event in the row's account does not reach it", %{account: account, victim: victim, elsewhere: elsewhere} do
      mismatched_trigger(account, victim, %{kind: "event", cron: nil, event: "deploy.done"})

      assert {:ok, %{fired: [], queued: [], skipped: []}} = Events.publish(account.id, "deploy.done", %{}, source: "api")
      assert {:ok, %{fired: [], queued: [], skipped: []}} = Events.publish(elsewhere.id, "deploy.done", %{}, source: "api")
      assert runs_in(victim) == []
    end

    test "a waiting delivery on it is dropped, not delivered", %{account: account, victim: victim} do
      trigger = mismatched_trigger(account, victim, %{kind: "event", cron: nil, event: "deploy.done"})
      {:ok, event} = Repo.insert(%Event{account_id: account.id, name: "deploy.done", source: "api", payload: %{}})
      {:ok, delivery} = Repo.insert(%Delivery{event_id: event.id, trigger_id: trigger.id})

      assert :dropped = Events.retry(delivery.id)
      assert Repo.reload!(delivery).status == "dropped"
      assert runs_in(victim) == []
    end

    test "a hook delivery is refused and nothing is held", %{account: account, victim: victim} do
      hook = legacy_hook!(account, victim)

      assert {:error, :not_found} = Hooks.handle_delivery(hook.token, %{"text" => "hi"}, "{}", [])
      assert runs_in(victim) == []
      assert Repo.aggregate("held_messages", :count) == 0
    end

    test "a hook delivery to a paused Agent in the other account is not held for it", %{account: account, victim: victim} do
      agent = Agents.get_agent(victim.account_id, victim.agent_id)
      {:ok, _} = Agents.Control.pause(agent)
      hook = legacy_hook!(account, victim)

      assert {:error, :not_found} = Hooks.handle_delivery(hook.token, %{"text" => "hi"}, "{}", [])
      assert Repo.aggregate("held_messages", :count) == 0
    end

    test "the registry starts no process for an account that does not own the subagent", %{account: account, victim: victim} do
      assert {:error, :not_found} = Registry.send_message(account.id, victim.id, "hi")
      refute Registry.alive?(account.id, victim.id, "default")
      assert runs_in(victim) == []
    end

  end

  describe "starting and resuming a subagent process" do
    setup %{account: account, own: own} do
      {:ok, agent} = Agents.create_agent(account.id, %{name: "Second", slug: "second-#{System.unique_integer([:positive])}"})
      %{sibling: create_subagent(account), other_agent: agent, own_agent_id: own.agent_id}
    end

    # A run the process would pick up from its log and ask the model about.
    defp parked_run(subagent) do
      {:ok, run} =
        Runs.create_run(%{account_id: subagent.account_id, subagent_id: subagent.id, trigger_type: "message", status: "running", input: %{"user_message" => "hi"}})

      {:ok, _} = Runs.append_event(run, %{event_type: "run_started", source: "system"})
      run
    end

    # Nothing reached the model or the log, and the run is as it was.
    defp untouched(run, events_before) do
      Process.sleep(200)
      assert length(Runs.list_events(run.id)) == events_before
      assert Runs.get_run!(run.id).status == "running"
    end

    test "start_link refuses an account that does not own the subagent", %{account: account, victim: victim} do
      assert {:error, :not_found} = SubagentProcess.start_link(subagent_id: victim.id, account_id: account.id)
      refute Registry.alive?(account.id, victim.id, "default")
      refute Registry.alive?(victim.account_id, victim.id, "default")
      assert runs_in(victim) == []
    end

    test "resume refuses an account that does not own the subagent", %{account: account, victim: victim} do
      run = parked_run(victim)
      LLM.set_responses([text("should not run")])

      assert {:error, :not_found} = Registry.resume_subagent(run.id, victim.id, account.id, conversation_key: "k")
      assert {:error, :not_found} = SubagentProcess.start_link(subagent_id: victim.id, account_id: account.id, resume_run_id: run.id)
      refute Registry.alive?(account.id, victim.id, "k")
      untouched(run, 1)
    end

    test "resume refuses a run of another subagent in the same account", %{account: account, own: own, sibling: sibling} do
      run = parked_run(sibling)
      LLM.set_responses([text("should not run")])

      assert {:error, :run_not_found} = Registry.resume_subagent(run.id, own.id, account.id, conversation_key: "k")
      refute Registry.alive?(account.id, own.id, "k")
      untouched(run, 1)
    end

    test "resume refuses a run of another account", %{account: account, own: own, victim: victim} do
      run = parked_run(victim)
      LLM.set_responses([text("should not run")])

      assert {:error, :run_not_found} = SubagentProcess.start_link(subagent_id: own.id, account_id: account.id, resume_run_id: run.id)
      untouched(run, 1)
    end

    test "resume refuses a run recorded under another Agent", %{account: account, own: own, other_agent: other_agent} do
      run = parked_run(own)
      Repo.update_all(from(r in Runs.Run, where: r.id == ^run.id), set: [agent_id: other_agent.id])
      LLM.set_responses([text("should not run")])

      assert {:error, :run_not_found} = Registry.resume_subagent(run.id, own.id, account.id, conversation_key: "k")
      untouched(run, 1)
    end

    test "resume refuses a run that does not exist", %{account: account, own: own} do
      assert {:error, :run_not_found} = Registry.resume_subagent(-1, own.id, account.id, conversation_key: "k")
    end

    test "the owner's own run still resumes and finishes", %{account: account, own: own} do
      run = parked_run(own)
      LLM.set_responses([text("done")])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{own.id}")

      assert {:ok, _pid} = Registry.resume_subagent(run.id, own.id, account.id, conversation_key: "k")
      assert_receive {:completed, _}, 5000
      assert Runs.get_run!(run.id).status == "completed"
    end
  end

  describe "forking a run" do
    setup %{account: account} do
      {:ok, second} = Agents.create_agent(account.id, %{name: "Second", slug: "second-#{System.unique_integer([:positive])}"})
      %{second: second}
    end

    # A parent run as older data could hold it: written around the changeset,
    # which would take `agent_id` from the subagent.
    defp legacy_run(account_id, subagent, agent_id) do
      run =
        Repo.insert!(%Runs.Run{
          account_id: account_id,
          subagent_id: subagent.id,
          agent_id: agent_id,
          trigger_type: "message",
          status: "completed",
          input: %{"user_message" => "hi"}
        })

      {:ok, _} = Runs.append_event(run, %{event_type: "run_started", source: "system"})
      Runs.get_run!(run.id)
    end

    defp counts do
      for t <- ~w(subagents conversations runs run_events), into: %{}, do: {t, Repo.aggregate(t, :count)}
    end

    test "a parent whose subagent is in another account forks nothing, with or without overrides", %{account: account, victim: victim} do
      parent = legacy_run(account.id, victim, victim.agent_id)
      before = counts()

      assert {:error, :not_found} = Fork.fork(parent, step: 0)
      assert {:error, :not_found} = Fork.fork(parent, step: 0, system_prompt: "variant", model: "other-model")
      assert counts() == before
      refute Repo.exists?(from s in Norns.Subagents.Subagent, where: like(s.name, ^"#{victim.name}-fork-%"))
    end

    test "a parent recorded under another Agent than its subagent's forks nothing", %{account: account, own: own, second: second} do
      parent = legacy_run(account.id, own, second.id)
      before = counts()

      assert {:error, :not_found} = Fork.fork(parent, step: 0)
      assert {:error, :not_found} = Fork.fork(parent, step: 0, system_prompt: "variant")
      assert counts() == before
    end

    test "the owner's forks still work, with and without overrides", %{account: account, own: own} do
      parent = legacy_run(account.id, own, own.agent_id)
      LLM.set_responses([text("one"), text("two")])

      assert {:ok, %{run: plain, subagent: same}} = Fork.fork(parent, step: 0)
      assert same.id == own.id and plain.account_id == account.id and plain.agent_id == own.agent_id

      assert {:ok, %{run: variant_run, subagent: variant}} = Fork.fork(parent, step: 0, system_prompt: "variant")
      assert variant.id != own.id
      assert {variant.account_id, variant.agent_id} == {account.id, own.agent_id}
      assert {variant_run.account_id, variant_run.agent_id} == {account.id, own.agent_id}
    end
  end

  describe "same owner" do
    test "a schedule, a hook and an event still start runs", %{account: account, own: own} do
      LLM.set_responses([text("a"), text("b"), text("c")])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{own.id}")

      {:ok, _} = Triggers.create_trigger(%{account_id: account.id, subagent_id: own.id, name: "s", cron: "* * * * *", message: "tick"})
      assert {1, 0} = Triggers.fire_due(minute())
      assert_receive {:completed, _}, 5000

      {:ok, hook} = Hooks.create_hook(%{account_id: account.id, subagent_id: own.id, name: "h"})
      assert {:ok, run_id} = Hooks.handle_delivery(hook.token, %{"text" => "hi"}, "{}", [])
      assert is_integer(run_id)
      assert_receive {:completed, _}, 5000

      {:ok, _} = Triggers.create_trigger(%{account_id: account.id, subagent_id: own.id, name: "e", kind: "event", event: "x.y", message: "ev"})
      assert {:ok, %{fired: [_]}} = Events.publish(account.id, "x.y", %{}, source: "api")
      assert_receive {:completed, _}, 5000

      assert length(runs_in(own)) == 3
    end
  end

  describe "events between Agents" do
    setup %{account: account} do
      n = System.unique_integer([:positive])
      {:ok, steward} = Agents.create_agent(account.id, %{name: "Steward", slug: "steward-#{n}"})
      {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls-#{n}"})
      {:ok, _} = Definition.push(account.id, steward, %{"subagents" => [%{"name" => "lead-#{n}", "system_prompt" => "Lead."}]})
      {:ok, _} = Definition.push(account.id, pls, %{"subagents" => [%{"name" => "manager-#{n}", "system_prompt" => "Manage."}]})
      manager = Norns.Subagents.get_subagent_by_name(account.id, "manager-#{n}")

      {:ok, trigger} =
        Triggers.create_trigger(%{account_id: account.id, subagent_id: manager.id, name: "t-#{n}", kind: "event", event: "#{steward.slug}.done", message: "ev"})

      %{steward: steward, pls: pls, manager: manager, trigger: trigger}
    end

    defp waiting_delivery(account, steward, trigger) do
      {:ok, event} = Repo.insert(%Event{account_id: account.id, name: trigger.event, source: "agent", agent_id: steward.id, payload: %{}})
      {:ok, delivery} = Repo.insert(%Delivery{event_id: event.id, trigger_id: trigger.id})
      delivery
    end

    test "a waiting delivery is dropped once the publisher's grant is revoked", ctx do
      %{account: account, steward: steward, pls: pls, manager: manager, trigger: trigger} = ctx
      {:ok, grant} = Grants.create(steward, pls.slug, "events")
      delivery = waiting_delivery(account, steward, trigger)

      {:ok, _} = Grants.revoke(steward, grant.id)
      Phoenix.PubSub.subscribe(Norns.PubSub, Events.topic(account.id))
      assert :dropped = Events.retry(delivery.id)
      assert Repo.reload!(delivery).status == "dropped"
      assert_received :events_changed
      assert runs_in(manager) == []
    end

    test "a waiting delivery is dropped, and the page told, once the grant expires", ctx do
      %{account: account, steward: steward, pls: pls, manager: manager, trigger: trigger} = ctx
      {:ok, grant} = Grants.create(steward, pls.slug, "events")
      Repo.update_all(from(g in Norns.Agents.Grant, where: g.id == ^grant.id), set: [expires_at: DateTime.add(DateTime.utc_now(), -60)])
      delivery = waiting_delivery(account, steward, trigger)
      Phoenix.PubSub.subscribe(Norns.PubSub, Events.topic(account.id))

      assert :dropped = Events.retry(delivery.id)
      assert %{status: "dropped", last_error: "not granted"} = Repo.reload!(delivery)
      assert_received :events_changed
      assert runs_in(manager) == []
    end

    test "the other drops tell the page too", %{account: account, steward: steward, trigger: trigger} do
      Phoenix.PubSub.subscribe(Norns.PubSub, Events.topic(account.id))

      stale = waiting_delivery(account, steward, %{trigger | event: trigger.event})
      Repo.update_all(from(e in Event, where: e.id == ^stale.event_id), set: [inserted_at: DateTime.add(DateTime.utc_now(), -2 * 86_400), source: "api"])
      assert :dropped = Events.retry(stale.id)
      assert_received :events_changed

      gone = waiting_delivery(account, steward, trigger)
      Repo.update_all(from(t in Trigger, where: t.id == ^trigger.id), set: [enabled: false])
      assert :dropped = Events.retry(gone.id)
      assert_received :events_changed
    end

    test "a waiting delivery still goes through while the grant holds", ctx do
      %{account: account, steward: steward, pls: pls, manager: manager, trigger: trigger} = ctx
      {:ok, _} = Grants.create(steward, pls.slug, "events")
      delivery = waiting_delivery(account, steward, trigger)
      LLM.set_responses([text("seen")])
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{manager.id}")

      assert :ok = Events.retry(delivery.id)
      assert_receive {:completed, _}, 5000
      assert Repo.reload!(delivery).status == "delivered"
      assert [_] = runs_in(manager)
    end
  end
end
