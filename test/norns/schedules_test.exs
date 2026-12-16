defmodule Norns.SchedulesTest do
  use Norns.DataCase, async: false

  alias Norns.{Repo, Runs, Schedules, Triggers}
  alias Norns.Triggers.Trigger
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        subagent_id: subagent.id,
        trigger_type: "message",
        status: "completed",
        input: %{"user_message" => "remind me"}
      })

    %{account: account, subagent: subagent, run: run}
  end

  defp ctx(account, subagent, run, call \\ "call_1") do
    %{account_id: account.id, subagent: subagent, run: run, conversation_key: "chat-1", tool_call_id: call}
  end

  defp minute(datetime) do
    %{datetime | second: 0, microsecond: {0, 6}}
  end

  defp await_run_completion(subagent_id) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent_id}")

    receive do
      {:completed, _} -> :ok
      {:error, _} -> :ok
    after
      5000 -> flunk("run did not finish")
    end
  end

  describe "create/2" do
    test "a one-time follow-up is a self-scheduled trigger bound to the conversation", %{account: a, subagent: s, run: r} do
      assert {:ok, %{"id" => id, "next_fire_at" => next}} =
               Schedules.create(ctx(a, s, r), %{"message" => "check on the invoice", "in_minutes" => 90, "name" => "invoice"})

      trigger = Repo.get!(Trigger, id)
      assert trigger.kind == "once"
      assert trigger.self_scheduled
      assert trigger.created_by_run_id == r.id
      assert trigger.conversation_key == "chat-1"
      assert trigger.name == "invoice"
      assert DateTime.diff(trigger.fire_at, DateTime.utc_now()) in 5300..5400
      assert is_binary(next)
    end

    test "a wall-clock time without an offset is read in the time zone", %{account: a, subagent: s, run: r} do
      {:ok, %{"id" => id}} =
        Schedules.create(ctx(a, s, r), %{"message" => "x", "at" => "2027-01-15T09:00:00", "timezone" => "America/Toronto"})

      assert Repo.get!(Trigger, id).fire_at == ~U[2027-01-15 14:00:00.000000Z]
    end

    test "a recurring schedule keeps its cron and time zone", %{account: a, subagent: s, run: r} do
      {:ok, desc} =
        Schedules.create(ctx(a, s, r), %{"message" => "weekly check-in", "cron" => "0 9 * * 1", "timezone" => "Europe/Paris"})

      assert desc["cron"] == "0 9 * * 1"
      assert desc["timezone"] == "Europe/Paris"
      assert is_binary(desc["next_fire_at"])
      assert Repo.get!(Trigger, desc["id"]).kind == "schedule"
    end

    test "the same call made again (a replay) returns the schedule it already made", %{account: a, subagent: s, run: r} do
      args = %{"message" => "x", "in_minutes" => 10}
      {:ok, %{"id" => id}} = Schedules.create(ctx(a, s, r), args)
      {:ok, %{"id" => ^id}} = Schedules.create(ctx(a, s, r), args)
      {:ok, %{"id" => other}} = Schedules.create(ctx(a, s, r, "call_2"), args)

      assert other != id
      assert Repo.aggregate(Trigger, :count) == 2
    end

    test "labels may repeat", %{account: a, subagent: s, run: r} do
      args = %{"message" => "x", "in_minutes" => 10, "name" => "check in"}
      assert {:ok, _} = Schedules.create(ctx(a, s, r, "c1"), args)
      assert {:ok, _} = Schedules.create(ctx(a, s, r, "c2"), args)
    end

    test "refuses bad timing", %{account: a, subagent: s, run: r} do
      c = ctx(a, s, r)
      assert {:error, "message is required" <> _} = Schedules.create(c, %{"in_minutes" => 5})
      assert {:error, "give exactly one" <> _} = Schedules.create(c, %{"message" => "x"})
      assert {:error, "give exactly one" <> _} = Schedules.create(c, %{"message" => "x", "in_minutes" => 5, "cron" => "0 9 * * *"})
      assert {:error, "at is in the past" <> _} = Schedules.create(c, %{"message" => "x", "at" => "2020-01-01T00:00:00Z"})
      assert {:error, "at must be" <> _} = Schedules.create(c, %{"message" => "x", "at" => "next tuesday"})
      assert {:error, "at is more than" <> _} = Schedules.create(c, %{"message" => "x", "at" => "2099-01-01T00:00:00Z"})
      assert {:error, "timezone" <> _} = Schedules.create(c, %{"message" => "x", "in_minutes" => 5, "timezone" => "Mars/Base"})
      assert {:error, "cron" <> _} = Schedules.create(c, %{"message" => "x", "cron" => "nope"})
      assert {:error, "@reboot" <> _} = Schedules.create(c, %{"message" => "x", "cron" => "@reboot"})
    end

    test "refuses a cron that fires more often than the minimum gap", %{account: a, subagent: s, run: r} do
      c = ctx(a, s, r)
      assert {:error, "cron fires every 5 minutes" <> _} = Schedules.create(c, %{"message" => "x", "cron" => "*/5 * * * *"})
      # Mostly hourly, but two firings 5 minutes apart on Mondays.
      assert {:error, "cron fires every 5 minutes" <> _} = Schedules.create(c, %{"message" => "x", "cron" => "0,5 9 * * 1"})
      assert {:ok, _} = Schedules.create(c, %{"message" => "x", "cron" => "*/15 * * * *"})
    end

    test "caps active schedules per Agent, across its subagents", %{account: a, subagent: s, run: r} do
      Application.put_env(:norns, Schedules, max_active: 2)
      on_exit(fn -> Application.delete_env(:norns, Schedules) end)

      sibling = create_subagent(a, %{name: "sibling"})
      assert {:ok, _} = Schedules.create(ctx(a, s, r, "c1"), %{"message" => "x", "in_minutes" => 5})
      assert {:ok, _} = Schedules.create(ctx(a, sibling, r, "c2"), %{"message" => "x", "in_minutes" => 5})
      assert {:error, "this agent already has 2 active schedules" <> _} =
               Schedules.create(ctx(a, s, r, "c3"), %{"message" => "x", "in_minutes" => 5})

      # Triggers people make don't count.
      {:ok, _} =
        Triggers.create_trigger(%{account_id: a.id, subagent_id: s.id, name: "dev", cron: "0 9 * * *", message: "x"})

      [first | _] = Repo.all(Trigger)
      {:ok, _} = Schedules.cancel(a.id, first.subagent_id, first.id)
      assert {:ok, _} = Schedules.create(ctx(a, s, r, "c3"), %{"message" => "x", "in_minutes" => 5})
    end

    test "copies where a connection run answers", %{account: a, subagent: s} do
      origin = %{
        "kind" => "channel",
        "connection_id" => 42,
        "connection" => "team-slack",
        "channel" => "general",
        "address" => %{"channel" => "C1", "thread" => "T1"},
        "sender" => "U1"
      }

      {:ok, run} =
        Runs.create_run(%{account_id: a.id, subagent_id: s.id, trigger_type: "channel", status: "running", origin: origin})

      {:ok, %{"id" => id}} = Schedules.create(ctx(a, s, run), %{"message" => "x", "in_minutes" => 5})

      assert Repo.get!(Trigger, id).reply_to == %{
               "connection_id" => 42,
               "connection" => "team-slack",
               "channel" => "general",
               "address" => %{"channel" => "C1", "thread" => "T1"}
             }
    end
  end

  describe "list/2 and cancel/3" do
    test "list and cancel only the subagent's own schedules", %{account: a, subagent: s, run: r} do
      other = create_subagent(a, %{name: "other"})
      {:ok, %{"id" => mine}} = Schedules.create(ctx(a, s, r, "c1"), %{"message" => "mine", "in_minutes" => 5})
      {:ok, %{"id" => theirs}} = Schedules.create(ctx(a, other, r, "c2"), %{"message" => "theirs", "in_minutes" => 5})

      {:ok, dev} =
        Triggers.create_trigger(%{account_id: a.id, subagent_id: s.id, name: "dev", cron: "0 9 * * *", message: "x"})

      assert {:ok, %{"now" => _, "schedules" => [%{"id" => ^mine, "message" => "mine"}]}} = Schedules.list(a.id, s.id)

      assert {:error, "no schedule" <> _} = Schedules.cancel(a.id, s.id, theirs)
      assert {:error, "no schedule" <> _} = Schedules.cancel(a.id, s.id, dev.id)
      assert {:ok, %{"cancelled" => ^mine}} = Schedules.cancel(a.id, s.id, mine)
      assert {:ok, %{"schedules" => []}} = Schedules.list(a.id, s.id)
    end
  end

  describe "firing" do
    test "a one-time follow-up fires once into its conversation, naming the run that set it", %{account: a, subagent: s, run: r} do
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "checked"}], stop_reason: "end_turn"}])

      {:ok, %{"id" => id}} = Schedules.create(ctx(a, s, r), %{"message" => "check the invoice", "in_minutes" => 1})
      due = minute(DateTime.add(DateTime.utc_now(), 120, :second))

      assert {1, 0} = Triggers.fire_due(due)
      await_run_completion(s.id)
      assert {0, 0} = Triggers.fire_due(DateTime.add(due, 60, :second))

      run = Runs.list_runs(s.id) |> Enum.find(&(&1.id != r.id))
      assert run.trigger_type == "schedule"
      assert run.input["user_message"] == "check the invoice"
      assert run.origin["kind"] == "schedule"
      assert run.origin["trigger_id"] == id
      assert run.origin["self_scheduled"] == true
      assert run.origin["scheduled_by_run_id"] == r.id
      assert run.origin_run_id == r.id
      assert Norns.Conversations.get_conversation(run.conversation_id).key == "chat-1"

      trigger = Repo.get!(Trigger, id)
      refute trigger.enabled
      assert trigger.last_fired_at == due
    end

    test "a one-time follow-up is not fired before its time", %{account: a, subagent: s, run: r} do
      {:ok, _} = Schedules.create(ctx(a, s, r), %{"message" => "later", "in_minutes" => 60})
      assert {0, 0} = Triggers.fire_due(minute(DateTime.utc_now()))
    end

    test "a follow-up of a connection run carries the address in its origin", %{account: a, subagent: s} do
      origin = %{"kind" => "channel", "connection_id" => 7, "address" => %{"chat" => "1"}, "channel" => "dm"}
      {:ok, run} = Runs.create_run(%{account_id: a.id, subagent_id: s.id, trigger_type: "channel", status: "completed", origin: origin})

      LLM.set_responses([%{content: [%{"type" => "text", "text" => "hi"}], stop_reason: "end_turn"}])
      {:ok, %{"id" => id}} = Schedules.create(ctx(a, s, run), %{"message" => "say hi", "in_minutes" => 1})

      {:ok, run_id} = Triggers.fire(Repo.get!(Trigger, id))
      await_run_completion(s.id)

      fired = Runs.get_run!(run_id)
      assert fired.origin["connection_id"] == 7
      assert fired.origin["address"] == %{"chat" => "1"}
      assert fired.origin["kind"] == "schedule"
    end
  end

  describe "the built-ins" do
    defp tool_use(id, name, input) do
      %{content: [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}], stop_reason: "tool_use"}
    end

    defp tool_result(run_id, name) do
      Enum.find(Runs.list_events(run_id), &(&1.event_type == "tool_result" && &1.payload["name"] == name))
    end

    test "a subagent schedules, lists and cancels its own follow-ups", %{account: a, subagent: s} do
      LLM.set_responses([
        tool_use("call_s", "schedule", %{"message" => "ask how the demo went", "in_minutes" => 1440, "name" => "demo"}),
        tool_use("call_l", "list_schedules", %{}),
        tool_use("call_bad", "schedule", %{"message" => "spam", "cron" => "* * * * *"}),
        %{content: [%{"type" => "text", "text" => "I'll check back tomorrow."}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: s.id, account_id: a.id, conversation_key: "dm-dana")
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{s.id}")
      {:ok, run_id} = SubagentProcess.send_message(pid, "remind me tomorrow")

      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not finish")
      end

      scheduled = tool_result(run_id, "schedule")
      assert scheduled.payload["is_error"] == false
      id = scheduled.payload["data"]["id"]

      trigger = Repo.get!(Trigger, id)
      assert trigger.self_scheduled
      assert trigger.created_by_run_id == run_id
      assert trigger.tool_call_id == "call_s"
      assert trigger.conversation_key == "dm-dana"

      listed = tool_result(run_id, "list_schedules")
      assert [%{"id" => ^id, "name" => "demo"}] = listed.payload["data"]["schedules"]

      refused =
        Runs.list_events(run_id)
        |> Enum.filter(&(&1.event_type == "tool_result" && &1.payload["name"] == "schedule"))
        |> Enum.find(& &1.payload["is_error"])

      assert refused.payload["kind"] == "schedule_error"
      assert refused.payload["data"]["error"] =~ "shortest allowed gap"

      LLM.set_responses([
        tool_use("call_c", "cancel_schedule", %{"schedule_id" => id}),
        %{content: [%{"type" => "text", "text" => "Cancelled."}], stop_reason: "end_turn"}
      ])

      {:ok, run2} = SubagentProcess.send_message(pid, "never mind")

      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not finish")
      end

      assert tool_result(run2, "cancel_schedule").payload["data"]["cancelled"] == id
      assert Repo.get(Trigger, id) == nil
    end

    test "a tool policy can withhold schedule", %{account: a} do
      s = create_subagent(a, %{name: "no-sched", model_config: %{"tools" => %{"builtins" => ["list_schedules"]}}})

      LLM.set_responses([
        tool_use("call_s", "schedule", %{"message" => "x", "in_minutes" => 5}),
        %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: s.id, account_id: a.id)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{s.id}")
      {:ok, run_id} = SubagentProcess.send_message(pid, "go")

      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not finish")
      end

      assert tool_result(run_id, "schedule").payload["is_error"] == true
      assert Repo.aggregate(Trigger, :count) == 0
    end
  end
end
