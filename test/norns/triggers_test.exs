defmodule Norns.TriggersTest do
  use Norns.DataCase, async: false

  alias Norns.{Runs, Triggers}
  alias Norns.Agents.Registry
  alias Norns.TestWorker.LLM

  setup do
    tenant = create_tenant()
    agent = create_agent(tenant)
    %{tenant: tenant, agent: agent}
  end

  defp trigger_attrs(tenant, agent, attrs \\ %{}) do
    Map.merge(
      %{
        tenant_id: tenant.id,
        agent_id: agent.id,
        name: "trigger-#{System.unique_integer([:positive])}",
        cron: "* * * * *",
        message: "do the thing"
      },
      attrs
    )
  end

  defp minute(datetime \\ DateTime.utc_now()) do
    %{datetime | second: 0, microsecond: {0, 6}}
  end

  defp utc_minute(date, time), do: %{DateTime.new!(date, time, "Etc/UTC") | microsecond: {0, 6}}

  defp event_attrs(tenant, agent, attrs) do
    trigger_attrs(tenant, agent, Map.merge(%{kind: "event", cron: nil, event: "location.zone_changed"}, attrs))
  end

  defp await_run_completion(agent_id) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent_id}")

    receive do
      {:completed, _} -> :ok
      {:error, _} -> :ok
    after
      5000 -> flunk("run did not finish")
    end
  end

  describe "create_trigger/1" do
    test "creates with a valid cron expression", %{tenant: tenant, agent: agent} do
      assert {:ok, trigger} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: "0 9 * * 5"}))
      assert trigger.enabled == true
      assert trigger.last_fired_at == nil
    end

    test "accepts cron aliases", %{tenant: tenant, agent: agent} do
      assert {:ok, _} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: "@daily"}))
    end

    test "rejects an invalid cron expression", %{tenant: tenant, agent: agent} do
      for bad <- ["not cron", "* * *", "99 * * * *"] do
        assert {:error, changeset} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: bad}))
        assert Keyword.has_key?(changeset.errors, :cron)
      end
    end

    test "names are unique per tenant", %{tenant: tenant, agent: agent} do
      attrs = trigger_attrs(tenant, agent, %{name: "friday-report"})
      assert {:ok, _} = Triggers.create_trigger(attrs)
      assert {:error, changeset} = Triggers.create_trigger(attrs)
      assert Keyword.has_key?(changeset.errors, :tenant_id) or match?([_ | _], changeset.errors)
    end
  end

  describe "listing and lookup" do
    test "list and get are tenant-scoped", %{tenant: tenant, agent: agent} do
      other_tenant = create_tenant()
      other_agent = create_agent(other_tenant)

      {:ok, mine} = Triggers.create_trigger(trigger_attrs(tenant, agent))
      {:ok, theirs} = Triggers.create_trigger(trigger_attrs(other_tenant, other_agent))

      assert Enum.map(Triggers.list_triggers(tenant.id), & &1.id) == [mine.id]
      assert Triggers.get_trigger(tenant.id, theirs.id) == nil
    end
  end

  describe "fire_due/1" do
    test "fires a due trigger and stamps the run as schedule-triggered", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "posted"}], stop_reason: "end_turn"}
      ])

      {:ok, trigger} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{message: "post the report"}))

      now = minute()
      assert {1, 0} = Triggers.fire_due(now)
      await_run_completion(agent.id)

      [run] = Runs.list_runs(agent.id)
      assert run.trigger_type == "schedule"
      assert run.origin == %{"kind" => "schedule", "trigger_id" => trigger.id}
      assert run.input["user_message"] == "post the report"

      assert Triggers.get_trigger(tenant.id, trigger.id).last_fired_at == now
    end

    test "a trigger fires at most once per minute", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "posted"}], stop_reason: "end_turn"}
      ])

      {:ok, _} = Triggers.create_trigger(trigger_attrs(tenant, agent))

      now = minute()
      assert {1, 0} = Triggers.fire_due(now)
      await_run_completion(agent.id)
      assert {0, 0} = Triggers.fire_due(now)

      assert length(Runs.list_runs(agent.id)) == 1
    end

    test "fires again in a later minute", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "one"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "two"}], stop_reason: "end_turn"}
      ])

      {:ok, _} = Triggers.create_trigger(trigger_attrs(tenant, agent))

      now = minute()
      assert {1, 0} = Triggers.fire_due(now)
      await_run_completion(agent.id)

      assert {1, 0} = Triggers.fire_due(DateTime.add(now, 60, :second))
      await_run_completion(agent.id)

      assert length(Runs.list_runs(agent.id)) == 2
    end

    test "a firing does not answer a question open in its conversation", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Book the 7pm show?"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "Booked."}], stop_reason: "end_turn"}
      ])

      {:ok, trigger} =
        Triggers.create_trigger(trigger_attrs(tenant, agent, %{conversation_key: "chat", message: "check in"}))

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent.id}")
      {:ok, run_id} = Registry.send_message(tenant.id, agent.id, "Buy me tickets", conversation_key: "chat")
      assert_receive {:waiting_for_user, _}, 5000

      # Skipped, as when the conversation is busy working. The question stays open.
      assert {0, 1} = Triggers.fire_due(minute())
      assert {:error, :busy} = Triggers.fire(trigger)
      assert %{"question" => "Book the 7pm show?"} = Runs.pending_question(Runs.get_run!(run_id))
      assert length(Runs.list_runs(agent.id)) == 1

      # The human's reply is still the answer.
      assert {:ok, ^run_id} = Registry.send_message(tenant.id, agent.id, "yes", conversation_key: "chat")
      assert_receive {:completed, _}, 5000
      # Let the process finish the run before the test's connection goes.
      {:ok, pid} = Registry.lookup(tenant.id, agent.id, "chat")
      assert %{status: :idle} = Norns.Agents.Process.get_state(pid)

      answer =
        Runs.list_events(run_id)
        |> Enum.find(&(&1.event_type == "tool_result" and &1.payload["name"] == "ask_human"))

      assert answer.payload["content"] == "yes"
    end

    test "skips disabled and non-matching triggers", %{tenant: tenant, agent: agent} do
      {:ok, _} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{enabled: false}))

      # 9am Friday only — fire_due at a known non-matching minute
      {:ok, _} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: "0 9 * * 5"}))
      not_friday = %{DateTime.new!(~D[2026-08-10], ~T[10:30:00], "Etc/UTC") | microsecond: {0, 6}}

      assert {0, 0} = Triggers.fire_due(not_friday)
      assert Runs.list_runs(agent.id) == []
    end
  end

  describe "fire/1" do
    test "manual fire does not consume the scheduled minute", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "one"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "two"}], stop_reason: "end_turn"}
      ])

      {:ok, trigger} = Triggers.create_trigger(trigger_attrs(tenant, agent))

      assert {:ok, _run_id} = Triggers.fire(trigger)
      await_run_completion(agent.id)
      assert Triggers.get_trigger(tenant.id, trigger.id).last_fired_at == nil

      assert {1, 0} = Triggers.fire_due(minute())
      await_run_completion(agent.id)

      assert length(Runs.list_runs(agent.id)) == 2
    end

    test "a persistent conversation_key keeps history across firings", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{content: [%{"type" => "text", "text" => "one"}], stop_reason: "end_turn"},
        %{content: [%{"type" => "text", "text" => "two"}], stop_reason: "end_turn"}
      ])

      {:ok, trigger} =
        Triggers.create_trigger(trigger_attrs(tenant, agent, %{conversation_key: "report-thread"}))

      {:ok, _} = Triggers.fire(trigger)
      await_run_completion(agent.id)
      {:ok, _} = Triggers.fire(trigger)
      await_run_completion(agent.id)

      [_first, second] = LLM.calls()
      # Second firing sees the first firing's history: user, assistant, user
      assert length(second.messages) == 3
    end
  end

  describe "time zones" do
    test "defaults to UTC and rejects an unknown zone", %{tenant: tenant, agent: agent} do
      assert {:ok, trigger} = Triggers.create_trigger(trigger_attrs(tenant, agent))
      assert trigger.timezone == "Etc/UTC"

      assert {:error, changeset} =
               Triggers.create_trigger(trigger_attrs(tenant, agent, %{timezone: "Mars/Olympus_Mons"}))

      assert Keyword.has_key?(changeset.errors, :timezone)
    end

    test "a cron is read on its zone's clock, across a clock change", %{tenant: tenant, agent: agent} do
      LLM.set_responses(
        for _ <- 1..2, do: %{content: [%{"type" => "text", "text" => "brief"}], stop_reason: "end_turn"}
      )

      {:ok, _} =
        Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: "30 7 * * *", timezone: "America/Toronto"}))

      # 07:30 UTC is 02:30 in Toronto: not yet.
      assert {0, 0} = Triggers.fire_due(utc_minute(~D[2026-12-07], ~T[07:30:00]))
      # 12:30 UTC is 07:30 EST.
      assert {1, 0} = Triggers.fire_due(utc_minute(~D[2026-12-07], ~T[12:30:00]))
      await_run_completion(agent.id)
      # In July it is EDT, and 07:30 is 11:30 UTC.
      assert {0, 0} = Triggers.fire_due(utc_minute(~D[2027-07-07], ~T[12:30:00]))
      assert {1, 0} = Triggers.fire_due(utc_minute(~D[2027-07-07], ~T[11:30:00]))
      await_run_completion(agent.id)
    end

    test "moving a trigger to another zone moves its firing", %{tenant: tenant, agent: agent} do
      {:ok, trigger} =
        Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: "30 7 * * *", timezone: "America/Vancouver"}))

      {:ok, moved} = Triggers.update_trigger(trigger, %{timezone: "America/Toronto"})
      assert moved.timezone == "America/Toronto"

      # 15:30 UTC is 07:30 in Vancouver but 10:30 in Toronto.
      assert {0, 0} = Triggers.fire_due(utc_minute(~D[2026-12-07], ~T[15:30:00]))
      assert Runs.list_runs(agent.id) == []
    end
  end

  describe "event triggers" do
    test "need an event name, not a cron", %{tenant: tenant, agent: agent} do
      assert {:ok, trigger} = Triggers.create_trigger(event_attrs(tenant, agent, %{}))
      assert trigger.kind == "event"
      assert trigger.cron == nil

      assert {:error, cs} = Triggers.create_trigger(event_attrs(tenant, agent, %{event: nil}))
      assert Keyword.has_key?(cs.errors, :event)

      assert {:error, cs} = Triggers.create_trigger(event_attrs(tenant, agent, %{event: "Has Spaces"}))
      assert Keyword.has_key?(cs.errors, :event)

      assert {:error, cs} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{kind: "sometimes"}))
      assert Keyword.has_key?(cs.errors, :kind)

      # A schedule still needs its cron.
      assert {:error, cs} = Triggers.create_trigger(trigger_attrs(tenant, agent, %{cron: nil}))
      assert Keyword.has_key?(cs.errors, :cron)
    end

    test "are never fired by the scheduler", %{tenant: tenant, agent: agent} do
      {:ok, _} = Triggers.create_trigger(event_attrs(tenant, agent, %{}))
      assert {0, 0} = Triggers.fire_due(minute())
    end

    test "an event starts a run with the rendered message", %{tenant: tenant, agent: agent} do
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "moved"}], stop_reason: "end_turn"}])

      {:ok, trigger} =
        Triggers.create_trigger(
          event_attrs(tenant, agent, %{message: "Owner is now in {{to}} (was {{from}}), near {{where.city}}."})
        )

      payload = %{"from" => "America/Vancouver", "to" => "America/Toronto", "where" => %{"city" => "Ottawa"}}
      assert {:ok, %{fired: [%{trigger_id: id, run_id: run_id}], skipped: []}} =
               Triggers.fire_event(tenant.id, "location.zone_changed", payload)

      assert id == trigger.id
      await_run_completion(agent.id)

      run = Runs.get_run!(run_id)
      assert run.trigger_type == "event"
      assert run.input["user_message"] == "Owner is now in America/Toronto (was America/Vancouver), near Ottawa."
      assert Triggers.get_trigger(tenant.id, trigger.id).last_fired_at
    end

    test "a message without placeholders gets the event appended", %{tenant: tenant, agent: agent} do
      {:ok, trigger} = Triggers.create_trigger(event_attrs(tenant, agent, %{message: "Something moved."}))

      text = Triggers.render_message(trigger, "location.zone_changed", %{"to" => "Europe/London"})
      assert text =~ "Something moved.\n\nEvent: location.zone_changed"
      assert text =~ ~s("to": "Europe/London")
    end

    test "only matching names, filters, tenants and enabled triggers fire", %{tenant: tenant, agent: agent} do
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "hi gym"}], stop_reason: "end_turn"}])

      {:ok, gym} =
        Triggers.create_trigger(
          event_attrs(tenant, agent, %{event: "location.enter", event_filter: %{"place" => "gym"}})
        )

      {:ok, _home} =
        Triggers.create_trigger(
          event_attrs(tenant, agent, %{event: "location.enter", event_filter: %{"place" => "home"}})
        )

      {:ok, _off} = Triggers.create_trigger(event_attrs(tenant, agent, %{event: "location.enter", enabled: false}))

      other = create_tenant()
      {:ok, _} = Triggers.create_trigger(event_attrs(other, create_agent(other), %{event: "location.enter"}))

      assert {:ok, %{fired: [%{trigger_id: id}], skipped: []}} =
               Triggers.fire_event(tenant.id, "location.enter", %{"place" => "gym"})

      assert id == gym.id
      await_run_completion(agent.id)

      assert {:ok, %{fired: [], skipped: []}} = Triggers.fire_event(tenant.id, "nobody.listens", %{})
      assert {:error, :invalid_event} = Triggers.fire_event(tenant.id, "Bad Name", %{})
    end

    test "an event does not answer a question open in its conversation", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{
          content: [
            %{"type" => "tool_use", "id" => "call_ask", "name" => "ask_human", "input" => %{"question" => "Which flight?"}}
          ],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "Noted."}], stop_reason: "end_turn"}
      ])

      {:ok, trigger} = Triggers.create_trigger(event_attrs(tenant, agent, %{conversation_key: "chat"}))

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent.id}")
      {:ok, run_id} = Registry.send_message(tenant.id, agent.id, "Book me home", conversation_key: "chat")
      assert_receive {:waiting_for_user, _}, 5000

      assert {:ok, %{fired: [], skipped: [%{trigger_id: id, reason: "busy"}]}} =
               Triggers.fire_event(tenant.id, "location.zone_changed", %{"to" => "Europe/London"})

      assert id == trigger.id
      assert %{"question" => "Which flight?"} = Runs.pending_question(Runs.get_run!(run_id))

      assert {:ok, ^run_id} = Registry.send_message(tenant.id, agent.id, "the 6pm", conversation_key: "chat")
      assert_receive {:completed, _}, 5000
      {:ok, pid} = Registry.lookup(tenant.id, agent.id, "chat")
      assert %{status: :idle} = Norns.Agents.Process.get_state(pid)
    end
  end
end
