defmodule Norns.CostsTest do
  use Norns.DataCase, async: true

  alias Norns.{Costs, Runs}

  # Haiku 4.5: $1 per million input, $5 per million output.
  @model "claude-haiku-4-5"

  defp run(account, subagent, attrs \\ %{}) do
    {:ok, run} =
      Runs.create_run(Map.merge(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{}, status: "completed"}, attrs))

    run
  end

  defp call(run, usage, model \\ @model) do
    {:ok, _} =
      Runs.append_event(run, %{
        event_type: "llm_response",
        source: "system",
        payload: %{"content" => "ok", "step" => 1, "model" => model, "usage" => usage}
      })
  end

  setup do
    account = create_account()
    boss = create_subagent(account, %{name: "boss"})
    helper = create_subagent(account, %{name: "helper"})

    parent = run(account, boss)
    child = run(account, helper, %{parent_run_id: parent.id, depth: 1})

    # Boss: $1. Helper (launched by boss): $1 in + $1 out = $2.
    call(parent, %{"input_tokens" => 1_000_000, "output_tokens" => 0})
    call(child, %{"input_tokens" => 600_000, "output_tokens" => 100_000, "cache_read_tokens" => 0})
    call(child, %{"input_tokens" => 400_000, "output_tokens" => 100_000})

    %{account: account, boss: boss, helper: helper, parent: parent, child: child}
  end

  test "overview credits own calls once and rolls sub-agent calls up to the launcher", ctx do
    report = Costs.overview(ctx.account.id)

    assert Decimal.equal?(report.total.usd, Decimal.new(3))
    assert report.tokens.calls == 3

    boss = Enum.find(report.subagents, &(&1.subagent_id == ctx.boss.id))
    helper = Enum.find(report.subagents, &(&1.subagent_id == ctx.helper.id))

    assert boss.name == "boss"
    assert Decimal.equal?(boss.own.usd, Decimal.new(1))
    assert Decimal.equal?(boss.rollup.usd, Decimal.new(3))
    assert Decimal.equal?(helper.own.usd, Decimal.new(2))
    assert Decimal.equal?(helper.rollup.usd, Decimal.new(2))
    assert hd(report.subagents).subagent_id == ctx.boss.id

    assert [%{agent_id: agent_id, subagents: 2} = agent] = report.agents
    assert agent_id == ctx.boss.agent_id
    assert Decimal.equal?(agent.cost.usd, Decimal.new(3))

    assert length(report.days) == 30
    {today, today_cost} = List.last(report.days)
    assert today == Date.utc_today()
    assert Decimal.equal?(today_cost.usd, Decimal.new(3))
  end

  test "agent detail breaks down models, sub-agents and runs", ctx do
    report = Costs.subagent_detail(ctx.account.id, ctx.boss.id, days: 7)

    assert Decimal.equal?(report.own.usd, Decimal.new(1))
    assert Decimal.equal?(report.rollup.usd, Decimal.new(3))
    assert length(report.days) == 7
    {_day, own, sub} = List.last(report.days)
    assert Decimal.equal?(own.usd, Decimal.new(1))
    assert Decimal.equal?(sub.usd, Decimal.new(2))

    assert [%{model: @model, calls: 1, uncached: 1_000_000, avg_context: 1_000_000, max_context: 1_000_000}] = report.models
    assert [%{subagent_id: helper_id, name: "helper"}] = report.subagents
    assert helper_id == ctx.helper.id

    # The child's spend counts toward the boss run that launched it.
    assert [%{run_id: run_id, cost: cost}] = report.top_runs
    assert run_id == ctx.parent.id
    assert Decimal.equal?(cost.usd, Decimal.new(3))

    helper = Costs.subagent_detail(ctx.account.id, ctx.helper.id)
    assert [%{calls: 2, avg_context: 500_000, max_context: 600_000}] = helper.models
    assert helper.subagents == []
  end

  test "flags calls with no price instead of counting them free", ctx do
    call(ctx.parent, %{"input_tokens" => 10, "output_tokens" => 10}, "mystery-model")

    report = Costs.overview(ctx.account.id)
    assert Decimal.equal?(report.total.usd, Decimal.new(3))
    assert [%{model: "mystery-model"}] = report.total.unpriced
  end

  test "does not count another tenant's calls", ctx do
    other = create_account()
    call(run(other, create_subagent(other)), %{"input_tokens" => 1_000_000, "output_tokens" => 0})

    assert Decimal.equal?(Costs.overview(ctx.account.id).total.usd, Decimal.new(3))
  end
end
