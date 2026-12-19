defmodule Norns.Agents.ModelKeysTest do
  @moduledoc "An Agent's own model keys: LLM tasks carry a stand-in, and the call is not the operator's to bill."

  use Norns.DataCase, async: false

  alias Norns.{Agents, Credentials, Runs}
  alias Norns.Agents.ModelKeys
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM

  defmodule TestLimits do
    @behaviour Norns.Limits

    @impl true
    def check_llm(call), do: send(:persistent_term.get({__MODULE__, :pid}), {:check_llm, call}) && :ok

    @impl true
    def record_usage(call), do: send(:persistent_term.get({__MODULE__, :pid}), {:usage, call})
  end

  setup do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})
    %{account: account, pls: pls, other: other}
  end

  defp credential(ctx, name, attrs \\ %{}) do
    {:ok, c} =
      Credentials.create_credential(
        Map.merge(%{"account_id" => ctx.account.id, "agent_id" => ctx.pls.id, "name" => name, "hosts" => ["api.anthropic.com"]}, attrs),
        "sk-ant-real"
      )

    c
  end

  test "provider_for knows prefixes and model families" do
    assert ModelKeys.provider_for("claude-sonnet-5-5") == "anthropic"
    assert ModelKeys.provider_for("anthropic/claude-opus-5-5") == "anthropic"
    assert ModelKeys.provider_for("openrouter/anthropic/claude-sonnet-5") == "openrouter"
    assert ModelKeys.provider_for("gpt-5") == "openai"
    assert ModelKeys.provider_for("o4-mini") == "openai"
    assert ModelKeys.provider_for("grok-4.7") == "xai"
    assert ModelKeys.provider_for("llama-4") == nil
    assert ModelKeys.provider_for(nil) == nil
  end

  test "put checks the provider and the credential", ctx do
    credential(ctx, "pls-anthropic")
    credential(ctx, "wrong-host", %{"hosts" => ["api.github.com"]})
    credential(ctx, "others", %{"agent_id" => ctx.other.id})

    assert {:error, [msg]} = ModelKeys.put(ctx.pls, %{"cohere" => "pls-anthropic"})
    assert msg =~ "not a provider"
    assert {:error, [msg]} = ModelKeys.put(ctx.pls, %{"anthropic" => "nope"})
    assert msg =~ "no credential"
    assert {:error, [msg]} = ModelKeys.put(ctx.pls, %{"anthropic" => "wrong-host"})
    assert msg =~ "api.anthropic.com"
    assert {:error, [msg]} = ModelKeys.put(ctx.pls, %{"anthropic" => "others"})
    assert msg =~ "another Agent"

    assert {:ok, agent} = ModelKeys.put(ctx.pls, %{"anthropic" => "pls-anthropic"})
    assert agent.model_keys == %{"anthropic" => "pls-anthropic"}
    assert {:ok, agent} = ModelKeys.put(agent, %{anthropic: nil})
    assert agent.model_keys == %{}
  end

  test "save_key stores the pasted key as the Agent's credential, and rotates it", ctx do
    assert {:ok, agent} = ModelKeys.save_key(ctx.pls, "anthropic", "sk-ant-first")
    assert agent.model_keys == %{"anthropic" => "pls-anthropic-key"}

    credential = Credentials.get_credential(ctx.account.id, "pls-anthropic-key")
    assert credential.agent_id == ctx.pls.id and credential.hosts == ["api.anthropic.com"]

    assert {:ok, _} = ModelKeys.save_key(agent, "anthropic", "sk-ant-second")
    %{"key" => stand_in} = ModelKeys.for_task(ctx.account.id, ctx.pls.id, "claude-sonnet-5-5", nil)
    assert {:ok, "sk-ant-second", _, _} = Credentials.resolve(stand_in, "api.anthropic.com")
    assert {:error, :host_not_allowed, _} = Credentials.resolve(stand_in, "api.openai.com")

    assert {:error, _} = ModelKeys.save_key(agent, "cohere", "x")
  end

  test "an LLM task carries a stand-in for the Agent's key, and its usage is the Agent's own", ctx do
    {:ok, _} = ModelKeys.save_key(ctx.pls, "anthropic", "sk-ant-real")
    subagent = create_subagent(ctx.account, %{agent_id: ctx.pls.id, model: "claude-sonnet-5-5"})

    {:ok, worker} = Norns.TestWorker.start_link(account: ctx.account.id, name: nil, tools: [], observer: self())
    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)

    :persistent_term.put({TestLimits, :pid}, self())
    Application.put_env(:norns, :limits, TestLimits)
    on_exit(fn -> Application.delete_env(:norns, :limits) end)

    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = Registry.send_message(ctx.account.id, subagent.id, "hi")

    receive do
      {:completed, %{run_id: ^run_id}} -> :ok
    after
      5_000 -> flunk("run did not complete")
    end

    assert_received {:llm_task, %{model_key: %{"provider" => "anthropic", "host" => "api.anthropic.com", "key" => "nst_" <> _}} = task}
    refute inspect(task) =~ "sk-ant-real"

    assert_received {:check_llm, %{own_key: true}}
    assert_received {:usage, %{own_key: true, shared_worker: false}}

    [event] = run_id |> Runs.list_events() |> Enum.filter(&(&1.event_type == "llm_response"))
    assert event.payload["own_key"] == true
    refute Map.has_key?(event.payload, "shared_worker")
  end

  test "no key for the model's provider: the task carries none", ctx do
    {:ok, _} = ModelKeys.save_key(ctx.pls, "openai", "sk-openai")
    assert ModelKeys.for_task(ctx.account.id, ctx.pls.id, "claude-sonnet-5-5", 1) == nil
    assert %{"provider" => "openai"} = ModelKeys.for_task(ctx.account.id, ctx.pls.id, "gpt-5", 1)
    assert ModelKeys.for_task(ctx.account.id, ctx.other.id, "gpt-5", 1) == nil
  end
end
