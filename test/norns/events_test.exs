defmodule Norns.EventsTest do
  @moduledoc "The event bus: publishing, who receives what, waiting deliveries, the publish built-in."

  use Norns.DataCase, async: false

  alias Norns.{Agents, Events, Runs, Triggers}
  alias Norns.Agents.{Definition, Grants}
  alias Norns.Events.{Delivery, Event}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    n = System.unique_integer([:positive])
    {:ok, steward} = Agents.create_agent(account.id, %{name: "Steward", slug: "steward-#{n}"})
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls-#{n}"})

    {:ok, _} =
      Definition.push(account.id, steward, %{
        "subagents" => [
          %{"name" => "lead-#{n}", "system_prompt" => "Lead.", "model_config" => %{"tools" => %{"builtins" => ["publish"]}}},
          %{"name" => "watcher-#{n}", "system_prompt" => "Watch."}
        ]
      })

    {:ok, _} = Definition.push(account.id, pls, %{"subagents" => [%{"name" => "manager-#{n}", "system_prompt" => "Manage."}]})

    lead = Norns.Subagents.get_subagent_by_name(account.id, "lead-#{n}")
    watcher = Norns.Subagents.get_subagent_by_name(account.id, "watcher-#{n}")
    manager = Norns.Subagents.get_subagent_by_name(account.id, "manager-#{n}")

    %{account: account, steward: steward, pls: pls, lead: lead, watcher: watcher, manager: manager}
  end

  defp subscribe(account, subagent, event, attrs \\ %{}) do
    {:ok, t} =
      Triggers.create_trigger(
        Map.merge(
          %{account_id: account.id, subagent_id: subagent.id, name: "t-#{System.unique_integer([:positive])}", kind: "event", event: event, message: "Event: {{pr}}"},
          attrs
        )
      )

    t
  end

  defp text(t), do: %{content: [%{"type" => "text", "text" => t}], stop_reason: "end_turn"}

  test "an Agent's event goes to its own triggers, and to another Agent's only with a grant", ctx do
    %{account: account, steward: steward, pls: pls, watcher: watcher, manager: manager} = ctx
    name = "#{steward.slug}.pr_waiting"
    own = subscribe(account, watcher, name)
    other = subscribe(account, manager, name)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{watcher.id}")
    LLM.set_responses([text("seen"), text("seen")])

    assert {:ok, %{"event" => ^name, "delivered" => 1, "waiting" => 0}} =
             Events.tool_publish(steward, nil, nil, %{"event" => "pr_waiting", "payload" => %{"pr" => "norns#184"}})

    assert_receive {:completed, _}, 5000
    assert [run] = Runs.list_runs(watcher.id)
    assert run.input["user_message"] == "Event: norns#184"
    assert Runs.list_runs(manager.id) == []

    # The publisher grants pls its events.
    {:ok, _} = Grants.create(steward, pls.slug, "events")
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{manager.id}")
    assert {:ok, %{"delivered" => 2}} = Events.tool_publish(steward, nil, nil, %{"event" => "pr_waiting", "payload" => %{"pr" => "norns#190"}})
    assert_receive {:completed, _}, 5000
    assert [_] = Runs.list_runs(manager.id)

    [latest | _] = Events.list(account.id)
    assert latest.name == name and latest.source == "agent" and latest.agent_id == steward.id
    assert latest.deliveries |> Enum.map(& &1.trigger_id) |> Enum.sort() == Enum.sort([own.id, other.id])

    # The grant at "events" is no door to ask at.
    assert {:error, :no_grant} = Grants.resolve(account.id, pls.id, steward.slug, nil)
  end

  test "core's events reach every Agent; API events only the key's", ctx do
    %{account: account, steward: steward, watcher: watcher, manager: manager} = ctx
    subscribe(account, manager, "goal.report", %{message: "Goal: {{title}}"})
    subscribe(account, watcher, "deploy.done")
    LLM.set_responses([text("ok"), text("ok")])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{manager.id}")

    assert {:ok, %{fired: [_]}} = Events.publish(account.id, "goal.report", %{"title" => "Zero vulns"}, source: "core")
    assert_receive {:completed, _}, 5000

    other = Agents.create_agent(account.id, %{name: "Other", slug: "other-#{System.unique_integer([:positive])}"}) |> elem(1)
    assert {:ok, %{fired: [], queued: [], skipped: []}} = Triggers.fire_event(account.id, "deploy.done", %{}, [other.id])
    assert {:ok, %{fired: [_]}} = Triggers.fire_event(account.id, "deploy.done", %{}, [steward.id])
  end

  test "publish refuses core's namespaces and bad names, and a replayed call publishes once", ctx do
    %{account: account, steward: steward, watcher: watcher} = ctx
    {:ok, goal_agent} = Agents.create_agent(account.id, %{name: "Goal", slug: "goal"})
    assert {:error, "an Agent named goal can't publish" <> _} = Events.tool_publish(goal_agent, nil, nil, %{"event" => "report"})
    assert {:error, "event must be" <> _} = Events.tool_publish(steward, nil, nil, %{"event" => "Bad Name"})
    assert {:error, "payload must be an object"} = Events.tool_publish(steward, nil, nil, %{"event" => "x", "payload" => [1]})

    subscribe(account, watcher, "#{steward.slug}.done")
    LLM.set_responses([text("ok")])
    {:ok, run} = Runs.create_run(%{account_id: account.id, subagent_id: watcher.id, trigger_type: "message", status: "running"})
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{watcher.id}")
    assert {:ok, %{"delivered" => 1}} = Events.tool_publish(steward, run.id, "c1", %{"event" => "done"})
    assert_receive {:completed, _}, 5000
    assert {:ok, %{"delivered" => 1, "already_published" => true}} = Events.tool_publish(steward, run.id, "c1", %{"event" => "done"})
    assert Repo.aggregate(Event, :count) == 1
  end

  test "a waiting delivery is dropped after a day or when its trigger goes", ctx do
    %{account: account, watcher: watcher} = ctx
    t = subscribe(account, watcher, "x.y")
    {:ok, event} = Repo.insert(%Event{account_id: account.id, name: "x.y", source: "api", payload: %{}})
    {:ok, d1} = Repo.insert(%Delivery{event_id: event.id, trigger_id: t.id})
    Repo.update_all(from(e in Event, where: e.id == ^event.id), set: [inserted_at: DateTime.add(DateTime.utc_now(), -2 * 86_400)])
    assert :dropped = Events.retry(d1.id)
    assert Repo.reload(d1).status == "dropped"

    {:ok, fresh} = Repo.insert(%Event{account_id: account.id, name: "x.y", source: "api", payload: %{}})
    {:ok, d2} = Repo.insert(%Delivery{event_id: fresh.id, trigger_id: t.id})
    {:ok, _} = Triggers.update_trigger(t, %{enabled: false})
    assert :dropped = Events.retry(d2.id)

    assert Events.prune() == 0
    Repo.update_all(from(e in Event, where: e.id == ^event.id), set: [inserted_at: DateTime.add(DateTime.utc_now(), -31 * 86_400)])
    assert Events.prune() == 1
  end

  test "a subagent publishes with the built-in", ctx do
    %{account: account, steward: steward, lead: lead, watcher: watcher} = ctx
    subscribe(account, watcher, "#{steward.slug}.scan_done", %{message: "Scan done: {{total}}"})

    LLM.set_responses([
      %{content: [%{"type" => "tool_use", "id" => "pub1", "name" => "publish", "input" => %{"event" => "scan_done", "payload" => %{"total" => 69}}}], stop_reason: "tool_use"},
      text("done"),
      text("done")
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{lead.id}")
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{watcher.id}")
    {:ok, pid} = SubagentProcess.start_link(subagent_id: lead.id, account_id: account.id)
    SubagentProcess.send_message(pid, "scan")
    assert_receive {:completed, _}, 5000
    assert_receive {:completed, _}, 5000

    [run] = Runs.list_runs(lead.id)
    result = run.id |> Runs.list_events() |> Enum.find(&(&1.event_type == "tool_result" && &1.payload["name"] == "publish"))
    assert result
    assert [w] = Runs.list_runs(watcher.id)
    assert w.input["user_message"] == "Scan done: 69"
  end
end
