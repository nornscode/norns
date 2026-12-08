defmodule Norns.Tools.HealthTest do
  use Norns.DataCase, async: false

  alias Norns.Repo
  alias Norns.Tools.{CallStat, Health}
  alias Norns.Agents.Process, as: AgentProcess
  alias Norns.TestWorker.LLM

  setup do
    tenant = create_tenant()
    agent = create_agent(tenant)
    %{tenant: tenant, agent: agent}
  end

  defp record(tenant, agent, attrs) do
    {:ok, stat} =
      Health.record(
        Map.merge(%{tenant_id: tenant.id, realm_id: agent.realm_id, agent_id: agent.id, name: "search", status: "ok"}, attrs)
      )

    stat
  end

  describe "record/1" do
    test "measures the result's bytes and estimates its tokens", %{tenant: tenant, agent: agent} do
      stat = record(tenant, agent, %{content: String.duplicate("a", 10), duration_ms: 42})
      assert stat.result_bytes == 10
      assert stat.result_tokens == 3
      assert stat.duration_ms == 42
    end

    test "measures structured content as JSON", %{tenant: tenant, agent: agent} do
      content = [%{"type" => "text", "text" => "hi"}]
      stat = record(tenant, agent, %{content: content})
      assert stat.result_bytes == byte_size(Jason.encode!(content))
    end

    test "a bad row is reported, not raised", %{tenant: tenant} do
      assert {:error, _} = Health.record(%{tenant_id: tenant.id, name: "x", status: "bogus"})
    end
  end

  describe "summary/2" do
    test "one row per tool with outcome, latency, size and context share", %{tenant: tenant, agent: agent} do
      record(tenant, agent, %{content: String.duplicate("a", 400), duration_ms: 100, context_tokens: 1000})
      record(tenant, agent, %{content: String.duplicate("a", 200), duration_ms: 300, context_tokens: 1000})
      record(tenant, agent, %{status: "error", content: "boom", duration_ms: 50})
      record(tenant, agent, %{status: "timeout", duration_ms: 1000})
      record(tenant, agent, %{name: "fetch", content: "ok", duration_ms: 5})

      [search, fetch] = Health.summary(tenant.id)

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

    test "respects the realm scope and the tenant", %{tenant: tenant, agent: agent} do
      record(tenant, agent, %{content: "x"})
      other = create_tenant()

      assert [_] = Health.summary(tenant.id, realms: [agent.realm_id])
      assert [] = Health.summary(tenant.id, realms: [-1])
      assert [] = Health.summary(other.id)
    end

    test "leaves out calls older than the window", %{tenant: tenant, agent: agent} do
      stat = record(tenant, agent, %{content: "x"})
      old = DateTime.add(DateTime.utc_now(), -30, :day)
      Repo.update_all(from(s in CallStat, where: s.id == ^stat.id), set: [inserted_at: old])

      assert [] = Health.summary(tenant.id)
      assert [_] = Health.summary(tenant.id, since: DateTime.add(old, -1, :day))
    end
  end

  describe "the agent process" do
    test "records a worker tool's result with its latency and size", %{tenant: tenant, agent: agent} do
      LLM.set_responses([
        %{
          content: [%{"type" => "tool_use", "id" => "call_1", "name" => "web_search", "input" => %{"query" => "elixir"}}],
          stop_reason: "tool_use"
        },
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      {:ok, pid} = AgentProcess.start_link(agent_id: agent.id, tenant_id: tenant.id)
      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{agent.id}")
      AgentProcess.send_message(pid, "search")

      receive do
        {:completed, _} -> :ok
      after
        5000 -> flunk("run did not complete")
      end

      run_id = AgentProcess.get_state(pid).run_id
      [stat] = Repo.all(from(s in CallStat, where: s.run_id == ^run_id))

      assert stat.name == "web_search"
      assert stat.tool_call_id == "call_1"
      assert stat.status == "ok"
      assert stat.tenant_id == tenant.id
      assert stat.agent_id == agent.id
      assert stat.realm_id == agent.realm_id
      assert is_integer(stat.duration_ms) and stat.duration_ms >= 0
      assert stat.result_bytes > 0
    end
  end
end
