defmodule Norns.HistoryTest do
  use Norns.DataCase, async: true

  alias Norns.{Agents, History, Runs}

  setup do
    account = create_account()
    subagent = create_subagent(account, %{name: "steward"})
    {:ok, other_agent} = Agents.create_agent(account.id, %{name: "other", slug: "other"})
    outsider = create_subagent(account, %{name: "outsider", agent_id: other_agent.id})
    %{account: account, subagent: subagent, outsider: outsider, scope: [subagent.agent_id]}
  end

  defp run(account, subagent, attrs \\ %{}) do
    {:ok, run} =
      Runs.create_run(Map.merge(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "message", status: "completed"}, attrs))

    run
  end

  defp event(run, type, payload) do
    {:ok, e} = Runs.append_event(run, %{event_type: type, payload: payload})
    e
  end

  describe "search/3" do
    test "finds messages, replies, tool calls and results", %{account: account, subagent: subagent, scope: scope} do
      r = run(account, subagent)
      event(r, "user_message", %{"content" => "My daughter's piano recital is on Friday", "step" => 0})
      event(r, "llm_response", %{"content" => "Noted, I'll remind you about the recital.", "step" => 1})
      event(r, "tool_call", %{"name" => "create_reminder", "arguments" => %{"title" => "Piano recital"}, "tool_call_id" => "t1", "step" => 1})
      event(r, "tool_result", %{"name" => "create_reminder", "content" => "reminder 88 created", "is_error" => false, "tool_call_id" => "t1", "step" => 1})
      event(r, "llm_request", %{"messages" => [%{"content" => "piano"}], "step" => 1, "message_count" => 1})

      {:ok, %{"hits" => hits}} = History.search(account.id, %{"query" => "piano recital"}, scope)

      types = hits |> Enum.map(& &1["event_type"]) |> Enum.sort()
      assert types == ["tool_call", "user_message"]
      assert Enum.all?(hits, &(&1["run_id"] == r.id and &1["agent"] == "steward"))
      assert Enum.any?(hits, &(&1["snippet"] =~ "**piano**"))

      {:ok, %{"hits" => [hit]}} = History.search(account.id, %{"query" => "reminder 88"}, scope)
      assert hit["event_type"] == "tool_result"
      assert hit["tool"] == "create_reminder"
    end

    test "matches a run's opening message as its task", %{account: account, subagent: subagent, scope: scope} do
      r = run(account, subagent, %{input: %{"user_message" => "book the dentist for March"}})

      {:ok, %{"hits" => [hit]}} = History.search(account.id, %{"query" => "dentist"}, scope)
      assert hit["event_type"] == "task"
      assert hit["run_id"] == r.id
    end

    test "never sees another Agent's runs", %{account: account, outsider: outsider, scope: scope} do
      r = run(account, outsider, %{input: %{"user_message" => "secret launch plan"}})
      event(r, "user_message", %{"content" => "the secret launch plan", "step" => 0})

      assert {:ok, %{"hits" => []}} = History.search(account.id, %{"query" => "secret"}, scope)
      assert {:ok, %{"hits" => [_ | _]}} = History.search(account.id, %{"query" => "secret"}, [outsider.agent_id])
    end

    test "never sees another account's runs", %{subagent: subagent, scope: scope} do
      other_account = create_account()
      other = create_subagent(other_account)
      r = run(other_account, other)
      event(r, "user_message", %{"content" => "cross tenant words", "step" => 0})

      assert {:ok, %{"hits" => []}} = History.search(subagent.account_id, %{"query" => "cross tenant"}, scope)
    end

    test "skips encrypted content", %{account: account, subagent: subagent, scope: scope} do
      r = run(account, subagent)
      event(r, "user_message", %{"content" => %{"$enc" => "v1", "kid" => "k", "n" => "n", "ct" => "ciphertext"}, "step" => 0})

      assert {:ok, %{"hits" => []}} = History.search(account.id, %{"query" => "ciphertext"}, scope)
    end

    test "filters by event type, agent, run and time", %{account: account, subagent: subagent, scope: scope} do
      r1 = run(account, subagent)
      r2 = run(account, subagent)
      event(r1, "user_message", %{"content" => "invoice from acme", "step" => 0})
      event(r2, "llm_response", %{"content" => "the acme invoice is paid", "step" => 1})

      assert {:ok, %{"hits" => [%{"run_id" => id}]}} =
               History.search(account.id, %{"query" => "acme", "event_types" => ["llm_response"]}, scope)

      assert id == r2.id
      assert {:ok, %{"hits" => [%{"run_id" => ^id}]}} = History.search(account.id, %{"query" => "acme", "run_id" => r2.id}, scope)
      assert {:ok, %{"hits" => []}} = History.search(account.id, %{"query" => "acme", "agent_name" => "nobody"}, scope)
      assert {:ok, %{"hits" => []}} = History.search(account.id, %{"query" => "acme", "since" => "2999-01-01"}, scope)
    end

    test "rejects bad arguments", %{account: account, scope: scope} do
      assert {:error, "query_required"} = History.search(account.id, %{}, scope)
      assert {:error, "invalid_event_type"} = History.search(account.id, %{"query" => "x", "event_types" => ["llm_request"]}, scope)
      assert {:error, "invalid_time"} = History.search(account.id, %{"query" => "x", "since" => "last tuesday"}, scope)
    end
  end

  describe "describe/2" do
    test "counts the scope's runs, subagents and events", %{account: account, subagent: subagent, outsider: outsider, scope: scope} do
      r = run(account, subagent)
      event(r, "user_message", %{"content" => "hi", "step" => 0})
      run(account, outsider)

      {:ok, d} = History.describe(account.id, scope)
      assert d["runs"] == 1
      assert [%{"name" => "steward", "runs" => 1}] = d["subagents"]
      assert %{"event_type" => "user_message", "count" => 1} in d["events"]
      assert "task" in d["search"]["matches"]
    end
  end
end
