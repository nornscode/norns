defmodule Norns.Subagents.ProcessCredentialsTest do
  @moduledoc "A tool task carries stand-ins for the credentials its subagent names, never the secrets."

  use Norns.DataCase, async: false

  alias Norns.{Agents, Credentials, Runs}
  alias Norns.Subagents.Registry
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool

  setup do
    account = create_account()
    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls", slug: "pls"})
    {:ok, other} = Agents.create_agent(account.id, %{name: "other", slug: "other"})

    subagent =
      create_subagent(account, %{
        agent_id: pls.id,
        model_config: %{"tools" => %{"credentials" => ["github", "stripe"]}}
      })

    {:ok, _} =
      Credentials.create_credential(
        %{"account_id" => account.id, "name" => "github", "every_agent" => true, "hosts" => ["api.github.com"]},
        "ghp_real_secret"
      )

    # Another Agent's: named by the subagent, but not its to use.
    {:ok, _} =
      Credentials.create_credential(
        %{"account_id" => account.id, "agent_id" => other.id, "name" => "stripe", "hosts" => ["api.stripe.com"]},
        "sk_live_other"
      )

    tool = %Tool{name: "gh_issue", description: "gh", input_schema: %{}, handler: fn _ -> {:ok, "done"} end}

    {:ok, worker} =
      Norns.TestWorker.start_link(account: account.id, name: nil, tools: [tool], observer: self())

    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    %{account: account, subagent: subagent}
  end

  test "the tool task gets stand-ins, and the stand-in resolves only at the gateway", ctx do
    LLM.set_responses([
      %{
        content: [%{"type" => "tool_use", "id" => "t1", "name" => "gh_issue", "input" => %{}}],
        stop_reason: "tool_use"
      },
      %{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}
    ])

    {:ok, run_id} = Registry.send_message(ctx.account.id, ctx.subagent.id, "file it")

    receive do
      {:completed, %{run_id: ^run_id}} -> :ok
    after
      5_000 -> flunk("run did not complete")
    end

    assert_received {:tool_task, %{tool_name: "gh_issue", credentials: credentials} = task}
    assert Map.keys(credentials) == ["github"]
    refute inspect(task) =~ "ghp_real_secret"

    assert {:ok, "ghp_real_secret", _, %{"r" => ^run_id, "t" => "t1"}} =
             Credentials.resolve(credentials["github"], "api.github.com")

    assert Runs.get_run!(run_id).status == "completed"
  end
end
