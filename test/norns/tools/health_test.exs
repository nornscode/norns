defmodule Norns.Tools.HealthTest do
  use Norns.DataCase, async: false

  alias Norns.Repo
  alias Norns.Tools.{CallStat, Health}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM

  setup do
    account = create_account()
    subagent = create_subagent(account)
    %{account: account, subagent: subagent}
  end

  defp record(account, subagent, attrs) do
    {:ok, stat} =
      Health.record(
        Map.merge(%{account_id: account.id, agent_id: subagent.agent_id, subagent_id: subagent.id, name: "search", status: "ok"}, attrs)
      )

    stat
  end

  describe "record/1" do
    test "measures the result's bytes and estimates its tokens", %{account: account, subagent: subagent} do
      stat = record(account, subagent, %{content: String.duplicate("a", 10), duration_ms: 42})
      assert stat.result_bytes == 10
      assert stat.result_tokens == 3
      assert stat.duration_ms == 42
    end

    test "measures structured content as JSON", %{account: account, subagent: subagent} do
      content = [%{"type" => "text", "text" => "hi"}]
      stat = record(account, subagent, %{content: content})
      assert stat.result_bytes == byte_size(Jason.encode!(content))
    end

    test "a bad row is reported, not raised", %{account: account} do
      assert {:error, _} = Health.record(%{account_id: account.id, name: "x", status: "bogus"})
    end
  end

  describe "summary/2" do
    test "one row per tool with outcome, latency, size and context share", %{account: account, subagent: subagent} do
      record(account, subagent, %{content: String.duplicate("a", 400), duration_ms: 100, context_tokens: 1000})
      record(account, subagent, %{content: String.duplicate("a", 200), duration_ms: 300, context_tokens: 1000})
      record(account, subagent, %{status: "error", content: "boom", duration_ms: 50})
      record(account, subagent, %{status: "timeout", duration_ms: 1000})
      record(account, subagent, %{name: "fetch", content: "ok", duration_ms: 5})

      [search, fetch] = Health.summary(account.id)

      assert search.name == "search"
      assert search.calls == 4
      assert search.errors == 1
      assert search.timeouts == 1
      assert search.failures == 2
      assert search.success_rate == 0.5
      assert search.avg_ms == 363
      assert search.max_ms == 1000
      assert search.max_bytes == 400
      assert search.total_tokens == 100 + 50 + 1
      # (100/1000 + 50/1000) / 2; rows without a context size don't count.
      assert search.avg_context_share == 0.075

      assert fetch.calls == 1
      assert fetch.success_rate == 1.0
    end

    test "respects the realm scope and the tenant", %{account: account, subagent: subagent} do
      record(account, subagent, %{content: "x"})
      other = create_account()

      assert [_] = Health.summary(account.id, agents: [subagent.agent_id])
      assert [] = Health.summary(account.id, agents: [-1])
      assert [] = Health.summary(other.id)
    end

    test "leaves out calls older than the window", %{account: account, subagent: subagent} do
      stat = record(account, subagent, %{content: "x"})
      old = DateTime.add(DateTime.utc_now(), -30, :day)
      Repo.update_all(from(s in CallStat, where: s.id == ^stat.id), set: [inserted_at: old])

      assert [] = Health.summary(account.id)
      assert [_] = Health.summary(account.id, since: DateTime.add(old, -1, :day))
    end
  end

  describe "the agent process" do
    test "records a worker tool's result with its latency and size", %{account: account, subagent: subagent} do
      LLM.set_responses([
        %{
          content: [%{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "elixir"}}],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
      SubagentProcess.send_message(pid, "search")

      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not complete")
      end

      run_id = SubagentProcess.get_state(pid).run_id
      [stat] = Repo.all(from(s in CallStat, where: s.run_id == ^run_id))

      assert stat.name == "web_search"
      assert stat.tool_call_id == "call_1"
      assert stat.status == "ok"
      assert stat.account_id == account.id
      assert stat.subagent_id == subagent.id
      assert stat.agent_id == subagent.agent_id
      assert is_integer(stat.duration_ms) and stat.duration_ms >= 0
      assert stat.result_bytes > 0
    end
  end
end
