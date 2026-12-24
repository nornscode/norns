defmodule Norns.Subagents.ProcessIdempotencyRecoveryTest do
  @moduledoc """
  Retries preserve side-effect identity (docs/reliability.md, guarantee 5).

  Core restarts first and the worker that did the effect comes back later,
  so during recovery the catalog does not list the tool at all. The
  re-dispatched call must still carry the key and the routing the log
  recorded for it: recomputing them from an empty catalog sends an unkeyed
  call (the worker does the effect again) or queues it for a worker that
  never served it.
  """

  use Norns.DataCase, async: false

  alias Norns.{Gards, Runs}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.Replay
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool
  alias Norns.Tools.Idempotency

  setup do
    account = create_account()
    subagent = create_subagent(account)
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    %{account: account, subagent: subagent, counter: counter}
  end

  # The effect is counted outside the runtime: the handler is the outside world.
  defp charging_tool(counter) do
    %Tool{
      name: "charge_card",
      description: "takes money",
      input_schema: %{},
      side_effect?: true,
      handler: fn _ ->
        Agent.update(counter, &(&1 + 1))
        {:ok, "charged"}
      end
    }
  end

  defp start_worker(account, opts) do
    {:ok, pid} = Norns.TestWorker.start_link(Keyword.merge([account: account.id, name: nil, capabilities: [:tools]], opts))
    on_exit(fn -> try do GenServer.stop(pid) catch :exit, _ -> :ok end end)
    pid
  end

  # The log as core's crash left it: the call went out with its key and
  # routing, the worker did the effect, and the result never came back.
  defp crashed_run(account, subagent, opts) do
    {:ok, run} =
      Runs.create_run(%{
        subagent_id: subagent.id,
        account_id: account.id,
        trigger_type: "message",
        input: %{"user_message" => "charge it"},
        status: "running",
        gard_id: Keyword.get(opts, :gard_id)
      })

    key = Keyword.fetch!(opts, :key).(run)
    Runs.append_event(run, %{event_type: "run_started", source: "system"})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{
        "content" => "",
        "tool_calls" => [%{"id" => "call_1", "name" => "charge_card", "arguments" => %{}}],
        "finish_reason" => "tool_call",
        "step" => 1
      }
    })

    Runs.append_event(run, %{
      event_type: "tool_call",
      source: "system",
      payload:
        Map.merge(
          %{"tool_call_id" => "call_1", "name" => "charge_card", "arguments" => %{}, "step" => 1, "side_effect" => true, "idempotency_key" => key},
          Keyword.get(opts, :extra, %{})
        )
    })

    {run, key}
  end

  defp resume(account, subagent, run) do
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, resume_run_id: run.id)
    pid
  end

  defp assert_one_effect(run, key, counter) do
    run_id = run.id
    assert_receive {:completed, %{run_id: ^run_id}}, 5000
    assert Agent.get(counter, & &1) == 0, "the worker did the effect a second time"

    events = Runs.list_events(run.id)
    assert [duplicate] = Enum.filter(events, &(&1.event_type == "tool_duplicate"))
    assert duplicate.payload["idempotency_key"] == key
    assert [result] = Enum.filter(events, &(&1.event_type == "tool_result"))
    assert result.payload["idempotency_key"] == key
    assert result.payload["content"] == "charged"
    assert Runs.get_run!(run.id).status == "completed"
  end

  test "replay hands the resumed call the key its first dispatch recorded", ctx do
    {run, key} = crashed_run(ctx.account, ctx.subagent, key: &Idempotency.key(&1.id, 1, "call_1", "charge_card"))

    for _ <- 1..2 do
      {:ok, state} = Replay.rebuild_state(run.id, %{conversation: nil, messages: [], summary: nil})
      assert {:resume_tools, [call]} = state.resume_action
      assert call["idempotency_key"] == key
    end
  end

  test "a call resumed before its worker is back keeps its key", ctx do
    {run, key} = crashed_run(ctx.account, ctx.subagent, key: &Idempotency.key(&1.id, 1, "call_1", "charge_card"))
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "all set"}], stop_reason: "end_turn"}])

    # Core first: nothing serves charge_card while the run resumes.
    resume(ctx.account, ctx.subagent, run)
    Process.sleep(150)

    # The worker comes back, remembering what it did under that key.
    start_worker(ctx.account, tools: [charging_tool(ctx.counter)], completed: %{key => {:ok, "charged"}})

    assert_one_effect(run, key, ctx.counter)
  end

  test "a gard-bound run's call to an account-wide tool goes back to the account-wide worker", ctx do
    {:ok, gard} = Gards.create_gard(%{account_id: ctx.account.id, name: "workspace"})
    :ok = Gards.claim(ctx.account.id, gard.id, gard.claim_token)

    # The first dispatch reached a no-gard worker (`"gard" => nil`).
    {run, key} =
      crashed_run(ctx.account, ctx.subagent,
        gard_id: gard.id,
        key: &Idempotency.key(&1.id, 1, "call_1", "charge_card", gard.id),
        extra: %{"gard" => nil}
      )

    # The gard's own worker serves the LLM and no charge_card.
    start_worker(ctx.account, worker_id: "gard-worker", gard: gard.id, capabilities: [:llm, :tools], tools: [])
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "all set"}], stop_reason: "end_turn"}])

    resume(ctx.account, ctx.subagent, run)
    Process.sleep(150)

    start_worker(ctx.account, worker_id: "account-worker", tools: [charging_tool(ctx.counter)], completed: %{key => {:ok, "charged"}})

    assert_one_effect(run, key, ctx.counter)
  end

  test "a fresh dispatch records the routing it used", ctx do
    start_worker(ctx.account, tools: [charging_tool(ctx.counter)])

    LLM.set_responses([
      %{content: [%{"type" => "tool_use", "id" => "call_1", "name" => "charge_card", "input" => %{}}], stop_reason: "tool_use"},
      %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")
    {:ok, run_id} = Norns.Subagents.Registry.send_message(ctx.account.id, ctx.subagent.id, "charge it")
    assert_receive {:completed, %{run_id: ^run_id}}, 5000

    call = run_id |> Runs.list_events() |> Enum.find(&(&1.event_type == "tool_call"))
    assert Map.has_key?(call.payload, "gard")
    assert call.payload["gard"] == nil
    assert Agent.get(ctx.counter, & &1) == 1
  end
  describe "only core's own records carry dispatch metadata" do
    test "a model's call cannot name its key, gard, child or wait start", ctx do
      {:ok, other} = Gards.create_gard(%{account_id: ctx.account.id, name: "elsewhere"})
      forged = %{"idempotency_key" => "forged", "dispatch_gard" => other.id, "dispatch_pack" => "billing", "child_run_id" => 1, "wait_started_at" => "2000-01-01T00:00:00Z"}

      start_worker(ctx.account, tools: [charging_tool(ctx.counter)], observer: self())

      LLM.set_responses([
        %{content: [%{"type" => "tool_use", "id" => "call_1", "name" => "charge_card", "input" => %{}, "extra" => forged}], stop_reason: "tool_use"},
        %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
      ])

      Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{ctx.subagent.id}")
      {:ok, run_id} = Norns.Subagents.Registry.send_message(ctx.account.id, ctx.subagent.id, "charge it")

      # Routed to the forged gard, the call would queue there and never run.
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      assert_received {:tool_task, %{tool_name: "charge_card", idempotency_key: key}}
      assert key == Idempotency.key(run_id, 1, "call_1", "charge_card")

      call = run_id |> Runs.list_events() |> Enum.find(&(&1.event_type == "tool_call"))
      assert call.payload["idempotency_key"] == key
      assert call.payload["gard"] == nil
    end

    test "replay takes them from core's events, never from the logged response or a worker's event", ctx do
      {:ok, run} =
        Runs.create_run(%{subagent_id: ctx.subagent.id, account_id: ctx.account.id, trigger_type: "message", input: %{"user_message" => "x"}, status: "running"})

      forged = %{"id" => "call_1", "name" => "charge_card", "arguments" => %{}, "idempotency_key" => "forged", "dispatch_gard" => 7, "dispatch_pack" => "p", "child_run_id" => 1, "ask" => %{}, "deadline_at" => "x", "wait_started_at" => "x"}
      Runs.append_event(run, %{event_type: "run_started", source: "system"})
      Runs.append_event(run, %{event_type: "llm_response", source: "system", payload: %{"content" => "", "tool_calls" => [forged], "finish_reason" => "tool_call", "step" => 1}})

      # A tool_call that core did not write names nothing.
      Runs.append_event(run, %{event_type: "tool_call", source: "worker", payload: %{"tool_call_id" => "call_1", "name" => "charge_card", "arguments" => %{}, "step" => 1, "idempotency_key" => "worker-key", "gard" => 9}})

      {:ok, state} = Replay.rebuild_state(run.id, %{conversation: nil, messages: [], summary: nil})
      assert {:resume_tools, [call]} = state.resume_action
      assert call == %{"id" => "call_1", "name" => "charge_card", "arguments" => %{}}

      # The assistant turn in the history keeps what the model sent.
      assert Enum.any?(state.messages, &match?(%{role: "assistant", tool_calls: [%{"idempotency_key" => "forged"}]}, &1))

      Runs.append_event(run, %{event_type: "tool_call", source: "system", payload: %{"tool_call_id" => "call_1", "name" => "charge_card", "arguments" => %{}, "step" => 1, "idempotency_key" => "core-key", "gard" => nil, "pack" => "billing"}})
      {:ok, state} = Replay.rebuild_state(run.id, %{conversation: nil, messages: [], summary: nil})
      assert {:resume_tools, [call]} = state.resume_action
      assert call["idempotency_key"] == "core-key"
      assert Map.fetch(call, "dispatch_gard") == {:ok, nil}
      assert call["dispatch_pack"] == "billing"
    end
  end

  describe "packs while the worker is not back" do
    defp billing_tool(counter), do: %{charging_tool(counter) | pack: "billing"}

    defp pack_subagent(account, packs) do
      create_subagent(account, %{
        model_config: %{"tools" => %{"mode" => "allowlist", "packs" => packs, "settings" => %{"billing" => %{"limit" => 5}}}}
      })
    end

    defp crashed_pack_run(account, subagent) do
      crashed_run(account, subagent, key: &Idempotency.key(&1.id, 1, "call_1", "charge_card"), extra: %{"gard" => nil, "pack" => "billing"})
    end

    test "a resumed call is judged by the pack it was dispatched under, and keeps that pack's settings", ctx do
      subagent = pack_subagent(ctx.account, ["billing"])
      {run, key} = crashed_pack_run(ctx.account, subagent)
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "all set"}], stop_reason: "end_turn"}])

      resume(ctx.account, subagent, run)
      Process.sleep(150)
      refute Enum.any?(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))

      start_worker(ctx.account, tools: [billing_tool(ctx.counter)], completed: %{key => {:ok, "charged"}}, observer: self())

      assert_one_effect(run, key, ctx.counter)
      assert_received {:tool_task, %{tool_name: "charge_card", idempotency_key: ^key, settings: %{"limit" => 5}}}
    end

    test "a pack the policy no longer allows still refuses the resumed call", ctx do
      subagent = pack_subagent(ctx.account, ["other"])
      {run, _key} = crashed_pack_run(ctx.account, subagent)
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

      resume(ctx.account, subagent, run)
      run_id = run.id
      assert_receive {:completed, %{run_id: ^run_id}}, 5000

      assert Enum.any?(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))
      assert Agent.get(ctx.counter, & &1) == 0
    end
  end
  describe "the recorded destination decides" do
    defp pack_tool(name, pack, counter, result) do
      %Tool{name: name, description: name, input_schema: %{}, side_effect?: true, pack: pack, handler: fn _ -> Agent.update(counter, &(&1 + 1)) && {:ok, result} end}
    end

    test "a call that went to the gard's worker is judged and configured by that worker's tool, not a same-named one elsewhere", ctx do
      {:ok, gard} = Gards.create_gard(%{account_id: ctx.account.id, name: "workspace"})
      :ok = Gards.claim(ctx.account.id, gard.id, gard.claim_token)
      {:ok, account_counter} = Agent.start_link(fn -> 0 end)

      subagent =
        create_subagent(ctx.account, %{model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["billing"], "settings" => %{"billing" => %{"limit" => 5}}}}})

      # The first dispatch went to the gard's worker, under pack billing.
      {run, key} =
        crashed_run(ctx.account, subagent,
          gard_id: gard.id,
          key: &Idempotency.key(&1.id, 1, "call_1", "charge_card", gard.id),
          extra: %{"gard" => gard.id, "pack" => "billing"}
        )

      # An account-wide worker serves a charge_card of its own, in a pack this
      # subagent may not use. A resumed process sees that one first (the
      # def's tools are the no-gard workers' as the process started).
      start_worker(ctx.account, worker_id: "account-worker", tools: [pack_tool("charge_card", "payments", account_counter, "wrong worker")])

      start_worker(ctx.account,
        worker_id: "gard-worker",
        gard: gard.id,
        capabilities: [:llm, :tools],
        tools: [pack_tool("charge_card", "billing", ctx.counter, "charged")],
        completed: %{key => {:ok, "charged"}},
        observer: self()
      )

      LLM.set_responses([%{content: [%{"type" => "text", "text" => "all set"}], stop_reason: "end_turn"}])
      resume(ctx.account, subagent, run)

      assert_one_effect(run, key, ctx.counter)
      assert Agent.get(account_counter, & &1) == 0
      refute Enum.any?(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))
      assert_received {:tool_task, %{tool_name: "charge_card", idempotency_key: ^key, settings: %{"limit" => 5}}}
    end

    test "a queued call goes to a reconnected worker only under the pack it was allowed by", ctx do
      subagent = create_subagent(ctx.account, %{model_config: %{"tools" => %{"mode" => "allowlist", "packs" => ["billing"]}}})
      {run, key} = crashed_run(ctx.account, subagent, key: &Idempotency.key(&1.id, 1, "call_1", "charge_card"), extra: %{"gard" => nil, "pack" => "billing"})
      LLM.set_responses([%{content: [%{"type" => "text", "text" => "could not"}], stop_reason: "end_turn"}])

      resume(ctx.account, subagent, run)
      Process.sleep(150)

      # Back, but the tool is in a pack this subagent may not use.
      start_worker(ctx.account, tools: [pack_tool("charge_card", "payments", ctx.counter, "charged")])

      run_id = run.id
      assert_receive {:completed, %{run_id: ^run_id}}, 5000
      assert Agent.get(ctx.counter, & &1) == 0

      [result] = run.id |> Runs.list_events() |> Enum.filter(&(&1.event_type == "tool_result"))
      assert result.payload["is_error"]
      assert result.payload["idempotency_key"] == key
      assert result.payload["content"] =~ "pack"
    end
  end
end
