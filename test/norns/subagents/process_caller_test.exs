defmodule Norns.Subagents.ProcessCallerTest do
  @moduledoc """
  Runs carry the caller core stamped from their origin, workers see it on
  every task, and caller rules hide and refuse tools by it.
  """

  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  @personal %{
    "tools" => %{
      "owners" => ["person:slack-acme:U1"],
      "caller_rules" => [
        %{"tools" => ["gmail_*"], "callers" => ["owner", "trigger"], "shared" => false}
      ]
    }
  }

  setup do
    account = create_account()
    subagent = create_subagent(account, %{model_config: @personal})

    tools =
      for name <- ["gmail_send", "web_search"] do
        %Tool{
          name: name,
          description: name,
          input_schema: %{},
          handler: fn _ -> {:ok, "#{name} done"} end
        }
      end

    {:ok, worker} =
      Norns.TestWorker.start_link(account: account.id, name: nil, tools: tools, observer: self())

    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  defp origin(sender, dm?) do
    %{
      "kind" => "channel",
      "connection" => "slack-acme",
      "channel" => "general",
      "sender" => sender,
      "sender_name" => sender,
      "address" => %{"chat" => "C1", "dm" => dm?}
    }
  end

  defp send(account, subagent, origin) do
    {:ok, run_id} =
      Registry.send_message(account.id, subagent.id, "read my mail",
        origin: origin,
        trigger_type: "channel",
        conversation_key: "c-#{System.unique_integer([:positive])}"
      )

    receive do
      {:completed, %{run_id: ^run_id}} -> Runs.get_run!(run_id)
      {:error, %{run_id: ^run_id} = payload} -> flunk("run failed: #{inspect(payload)}")
    after
      5_000 -> flunk("run did not complete")
    end
  end

  defp call_gmail do
    LLM.set_responses([
      %{
        content: [%{"type" => "tool_use", "id" => "t1", "name" => "gmail_send", "input" => %{}}],
        stop_reason: "tool_use"
      },
      %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
    ])
  end

  defp offered(run),
    do: Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_request")).payload["tools"]

  test "the owner in a DM gets the personal tool, and the worker sees who is calling", ctx do
    call_gmail()
    run = send(ctx.account, ctx.subagent, origin("U1", true))

    assert %{"kind" => "person", "id" => "slack-acme:U1", "shared" => false} = run.caller
    assert "gmail_send" in offered(run)

    assert_received {:llm_task, %{caller: %{"id" => "slack-acme:U1"}}}

    assert_received {:tool_task,
                     %{
                       tool_name: "gmail_send",
                       caller: %{"kind" => "person", "id" => "slack-acme:U1"}
                     }}

    refute Enum.any?(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))
  end

  test "a colleague doesn't get it: hidden from the model and refused at dispatch", ctx do
    call_gmail()
    run = send(ctx.account, ctx.subagent, origin("U2", true))

    refute "gmail_send" in offered(run)
    assert "web_search" in offered(run)

    denial = Enum.find(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied"))
    assert denial.payload["policy"] == "caller"
    assert denial.payload["mode"] == "caller"
    assert denial.payload["reason"] == "caller_not_allowed"
    refute_received {:tool_task, %{tool_name: "gmail_send"}}
  end

  test "the owner in a shared channel doesn't get it either", ctx do
    call_gmail()
    run = send(ctx.account, ctx.subagent, origin("U1", false))

    assert run.caller["shared"] == true
    refute "gmail_send" in offered(run)

    assert Enum.find(Runs.list_events(run.id), &(&1.event_type == "tool_call_denied")).payload[
             "reason"
           ] == "shared_channel"
  end

  test "an API caller is its key, whatever source it claims", ctx do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    run =
      send(ctx.account, ctx.subagent, %{"kind" => "api", "api_key" => "pls-web", "source" => "U1"})

    assert run.caller == %{"kind" => "api", "id" => "pls-web", "via" => "api"}
    refute "gmail_send" in offered(run)
  end

  test "a launched sub-agent acts for the parent's caller", ctx do
    child = create_subagent(ctx.account, %{name: "helper", model_config: @personal})
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{child.id}")

    LLM.set_responses([
      %{
        content: [
          %{
            "type" => "tool_use",
            "id" => "l1",
            "name" => "launch_agent",
            "input" => %{"agent_name" => "helper", "message" => "go"}
          }
        ],
        stop_reason: "tool_use"
      },
      %{
        content: [%{"type" => "tool_use", "id" => "t1", "name" => "gmail_send", "input" => %{}}],
        stop_reason: "tool_use"
      },
      %{content: [%{"type" => "text", "text" => "child done"}], stop_reason: "end_turn"},
      %{content: [%{"type" => "text", "text" => "parent done"}], stop_reason: "end_turn"}
    ])

    parent = send(ctx.account, ctx.subagent, origin("U2", true))
    [child_run] = Runs.list_runs(child.id)

    assert %{
             "kind" => "agent",
             "id" => "subagent:" <> _,
             "run_id" => run_id,
             "for" => %{"id" => "slack-acme:U2"}
           } = child_run.caller

    assert run_id == parent.id

    assert Enum.find(Runs.list_events(child_run.id), &(&1.event_type == "tool_call_denied")).payload[
             "reason"
           ] == "caller_not_allowed"
  end
end
