defmodule NornsWeb.EventsLiveTest do
  use NornsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Norns.{Agents, Events, Triggers}
  alias Norns.TestWorker.LLM

  setup %{conn: conn} do
    account = create_account()
    %{conn: Plug.Test.init_test_session(conn, %{account_id: account.id}), account: account}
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
end
