defmodule NornsWeb.EventsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Events, Triggers}
  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    %{conn: log_in(conn, account), account: account}
  end

  test "shows each event, who published it and where it went, live", %{conn: conn, account: account} do
    {:ok, view, _} = live(conn, "/events")
    assert has_element?(view, "#events-empty")

    watcher = create_subagent(account, %{name: "watcher"})
    agent = Agents.get_agent(account.id, watcher.agent_id)
    {:ok, _} = Triggers.create_trigger(%{account_id: account.id, subagent_id: watcher.id, name: "prs", kind: "event", event: "#{agent.slug}.pr_waiting", message: "PR {{pr}}"})
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{watcher.id}")

    {:ok, %{"delivered" => 1}} = Events.tool_publish(agent, nil, nil, %{"event" => "pr_waiting", "payload" => %{"pr" => "norns#184"}})
    assert_receive {:completed, _}, 5000

    html = render(view)
    assert html =~ "#{agent.slug}.pr_waiting"
    assert html =~ "from #{agent.name}"
    assert html =~ "norns#184"
    assert has_element?(view, ~s([id^=delivery-] a[href^="/runs/"]))
  end

  test "a waiting delivery dropped when its grant goes shows as dropped without a reload", %{conn: conn, account: account} do
    n = System.unique_integer([:positive])
    {:ok, steward} = Agents.create_agent(account.id, %{name: "Steward", slug: "steward-#{n}"})
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls-#{n}"})
    {:ok, _} = Norns.Agents.Definition.push(account.id, pls, %{"subagents" => [%{"name" => "manager-#{n}", "system_prompt" => "Manage."}]})
    manager = Norns.Subagents.get_subagent_by_name(account.id, "manager-#{n}")

    {:ok, trigger} =
      Triggers.create_trigger(%{account_id: account.id, subagent_id: manager.id, name: "done", kind: "event", event: "#{steward.slug}.done", message: "ev"})

    {:ok, grant} = Norns.Agents.Grants.create(steward, pls.slug, "events")
    {:ok, event} = Norns.Repo.insert(%Norns.Events.Event{account_id: account.id, name: trigger.event, source: "agent", agent_id: steward.id, payload: %{}})
    {:ok, delivery} = Norns.Repo.insert(%Norns.Events.Delivery{event_id: event.id, trigger_id: trigger.id, last_error: "busy"})

    {:ok, view, _} = live(conn, "/events")
    assert render(view) =~ "waiting (busy)"

    {:ok, _} = Norns.Agents.Grants.revoke(steward, grant.id)
    assert :dropped = Events.retry(delivery.id)

    html = render(view)
    assert html =~ "dropped: not granted"
    refute html =~ "waiting (busy)"
  end
end
