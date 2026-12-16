defmodule Norns.Runs.CallerTest do
  use ExUnit.Case, async: true

  alias Norns.Runs.{Caller, Run}

  @channel %{
    "kind" => "channel",
    "source" => "slack",
    "connection" => "slack-acme",
    "connection_id" => 4,
    "channel" => "general",
    "sender" => "U123",
    "sender_name" => "Dana",
    "address" => %{"chat" => "C1", "dm" => false}
  }

  test "a channel message acts for its sender, and knows the channel was shared" do
    assert %{
             "kind" => "person",
             "id" => "slack-acme:U123",
             "name" => "Dana",
             "via" => "channel",
             "shared" => true
           } = Caller.from_origin(@channel)

    dm = put_in(@channel, ["address", "dm"], true)
    assert Caller.from_origin(dm)["shared"] == false
  end

  test "an API call is the key, never the client's source label" do
    caller =
      Caller.from_origin(%{"kind" => "api", "api_key" => "pls-web", "source" => "Dana via slack"})

    assert caller == %{"kind" => "api", "id" => "pls-web", "via" => "api"}
  end

  test "triggers, hooks, the dashboard and the socket" do
    assert %{"kind" => "trigger", "id" => "trigger:7", "via" => "schedule"} =
             Caller.from_origin(%{"kind" => "schedule", "trigger_id" => 7})

    assert %{"kind" => "trigger", "id" => "hook:3", "via" => "webhook"} =
             Caller.from_origin(%{"kind" => "webhook", "hook_id" => 3})

    assert %{"kind" => "api", "id" => "dashboard"} = Caller.from_origin(%{"kind" => "dashboard"})

    assert %{"kind" => "api", "id" => "socket"} =
             Caller.from_origin(%{"kind" => "api", "source" => "socket"})
  end

  test "a launched run acts for whoever its parent acted for, through any depth" do
    person = Caller.from_origin(@channel)
    parent = %Run{id: 10, subagent_id: 2, caller: person}

    child = Caller.from_origin(%{"kind" => "launch", "run_id" => 10}, parent)
    assert %{"kind" => "agent", "id" => "subagent:2", "run_id" => 10, "for" => ^person} = child

    grandchild =
      Caller.from_origin(%{"kind" => "launch", "run_id" => 11}, %Run{
        id: 11,
        subagent_id: 3,
        caller: child
      })

    assert grandchild["for"] == person
    assert Caller.principal(grandchild) == person
    assert Caller.shared?(grandchild)
  end

  test "a schedule an agent set for itself acts for whoever asked for it" do
    person = Caller.from_origin(@channel)
    scheduler = %Run{id: 20, subagent_id: 2, caller: person}

    origin = %{"kind" => "schedule", "trigger_id" => 8, "self_scheduled" => true, "scheduled_by_run_id" => 20}
    caller = Caller.from_origin(origin, scheduler)

    assert %{"kind" => "trigger", "id" => "trigger:8", "for" => ^person} = caller
    assert Caller.principal(caller) == person
    # A developer's trigger acts for no one in particular.
    assert Caller.principal(Caller.from_origin(%{"kind" => "schedule", "trigger_id" => 8})) ==
             %{"kind" => "trigger", "id" => "trigger:8", "via" => "schedule", "trigger_id" => 8}
  end

  test "retries and forks keep the original caller" do
    person = Caller.from_origin(@channel)
    parent = %Run{id: 10, subagent_id: 2, caller: person, origin: @channel}

    assert Caller.from_origin(%{"kind" => "retry", "run_id" => 10}, parent) == person
    assert Caller.from_origin(%{"kind" => "fork"}, parent) == person
    # A run from before callers were kept: read its origin.
    assert Caller.from_origin(%{"kind" => "retry"}, %{parent | caller: %{}}) == person
  end

  test "unknown origins have no caller" do
    assert Caller.from_origin(%{}) == %{}
    assert Caller.principal(%{}) == %{}
  end
end
