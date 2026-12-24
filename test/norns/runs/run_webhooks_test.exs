defmodule Norns.Runs.RunWebhooksTest do
  use Norns.DataCase, async: false

  alias Norns.Runs.{RunWebhook, RunWebhooks}
  alias Norns.Workers.HttpSignature

  setup do
    Norns.RunWebhookStub.install()
    account = create_account()
    subagent = create_subagent(account)

    {:ok, run} =
      Norns.Runs.create_run(%{
        subagent_id: subagent.id,
        account_id: account.id,
        trigger_type: "schedule",
        input: %{"user_message" => "[scheduled] morning brief"},
        status: "running"
      })

    %{account: account, subagent: subagent, run: run}
  end

  defp create(account, attrs \\ %{}) do
    {:ok, webhook} =
      RunWebhooks.create_run_webhook(
        Map.merge(%{account_id: account.id, url: "https://channel.example.com/norns/events"}, attrs)
      )

    webhook
  end

  test "create generates a secret and subscribes to every event by default", %{account: account} do
    webhook = create(account)
    assert String.length(webhook.secret) == 43
    assert webhook.events == RunWebhook.events()
    assert webhook.enabled
  end

  test "validates url and events", %{account: account} do
    assert {:error, changeset} =
             RunWebhooks.create_run_webhook(%{account_id: account.id, url: "ftp://nope"})

    assert Keyword.has_key?(changeset.errors, :url)

    assert {:error, changeset} =
             RunWebhooks.create_run_webhook(%{
               account_id: account.id,
               url: "https://x.test",
               events: ["run.started"]
             })

    assert Keyword.has_key?(changeset.errors, :events)

    assert {:error, changeset} =
             RunWebhooks.create_run_webhook(%{account_id: account.id, url: "https://x.test", events: []})

    assert Keyword.has_key?(changeset.errors, :events)
  end

  test "subscribed/2 filters by tenant, event and enabled", %{account: account} do
    all = create(account)
    waiting_only = create(account, %{events: ["run.waiting"]})
    _disabled = create(account, %{enabled: false})
    _other_account = create(create_account())

    assert Enum.map(RunWebhooks.subscribed(account.id, "run.waiting"), & &1.id) ==
             [all.id, waiting_only.id]

    assert Enum.map(RunWebhooks.subscribed(account.id, "run.completed"), & &1.id) == [all.id]
  end

  test "notify delivers run.waiting with the question, signed", %{account: account, run: run} do
    webhook = create(account)

    :ok =
      RunWebhooks.notify(account.id, run, :waiting_for_user, %{
        question: "Proceed?",
        tool_call_id: "toolu_1"
      })

    assert_receive {:run_webhook, %{event: "run.waiting", body: body, signature: sig}}, 2000
    assert :ok = HttpSignature.verify(webhook.secret, body, sig)

    assert %{
             "type" => "run.waiting",
             "run_id" => run_id,
             "subagent_id" => subagent_id,
             "trigger_type" => "schedule",
             "status" => "waiting",
             "question" => "Proceed?",
             "tool_call_id" => "toolu_1"
           } = Jason.decode!(body)

    assert run_id == run.id
    assert subagent_id == run.subagent_id
  end

  test "notify delivers run.completed with the output and run.failed with the error", %{
    account: account,
    run: run
  } do
    create(account)

    :ok = RunWebhooks.notify(account.id, run, :completed, %{output: "Good morning."})
    assert_receive {:run_webhook, %{event: "run.completed", body: body}}, 2000
    assert %{"type" => "run.completed", "status" => "completed", "output" => "Good morning."} = Jason.decode!(body)

    :ok = RunWebhooks.notify(account.id, run, :error, %{error: "boom"})
    assert_receive {:run_webhook, %{event: "run.failed", body: body}}, 2000
    assert %{"type" => "run.failed", "status" => "failed", "error" => "boom"} = Jason.decode!(body)
  end

  test "notify ignores broadcasts that are not state changes, and runs with no webhook", %{
    account: account,
    run: run
  } do
    create(account)
    :ok = RunWebhooks.notify(account.id, run, :tool_call, %{name: "now", arguments: %{}})
    :ok = RunWebhooks.notify(account.id, run, :llm_response, %{})
    :ok = RunWebhooks.notify(account.id, nil, :completed, %{output: "x"})
    refute_receive {:run_webhook, _}, 300
  end

  test "an unsubscribed event is not delivered", %{account: account, run: run} do
    create(account, %{events: ["run.waiting"]})
    :ok = RunWebhooks.notify(account.id, run, :completed, %{output: "x"})
    refute_receive {:run_webhook, _}, 300
  end

  test "deliver reports a non-2xx answer", %{account: account} do
    Norns.RunWebhookStub.install(401)
    webhook = create(account)
    assert {:error, {:status, 401}} = RunWebhooks.deliver(webhook, "run.test", RunWebhooks.test_body())
    assert_receive {:run_webhook, %{event: "run.test"}}, 2000
  end

  test "a run parking on ask_human and completing delivers both events through the process", %{
    account: account,
    subagent: subagent
  } do
    webhook = create(account)

    Norns.TestWorker.LLM.set_responses([
      %{
        content: [
          %{
            "type" => "tool_use",
            "id" => "toolu_ask",
            "name" => "ask_human",
            "input" => %{"question" => "Proceed?"}
          }
        ],
        stop_reason: "tool_use"
      },
      %{content: [%{"type" => "text", "text" => "Done."}], stop_reason: "end_turn"}
    ])

    {:ok, run_id} =
      Norns.Subagents.Registry.send_message(account.id, subagent.id, "do the thing",
        conversation_key: "webhook-test"
      )

    assert_receive {:run_webhook, %{event: "run.waiting", body: body, signature: sig}}, 5000
    assert :ok = HttpSignature.verify(webhook.secret, body, sig)
    assert %{"run_id" => ^run_id, "question" => "Proceed?", "trigger_type" => "message", "question_id" => "1:toolu_ask"} =
             Jason.decode!(body)

    run = Norns.Runs.get_run!(run_id)
    :ok = Norns.Subagents.Registry.reply_to_human(account.id, run, "yes")

    assert_receive {:run_webhook, %{event: "run.completed", body: body}}, 5000
    assert %{"run_id" => ^run_id, "output" => "Done."} = Jason.decode!(body)
  end

  test "a cancelled run is delivered as run.failed, with or without a process", %{
    account: account,
    subagent: subagent,
    run: orphan
  } do
    create(account)

    Norns.TestWorker.LLM.set_responses([
      %{
        content: [%{"type" => "tool_use", "id" => "toolu_ask", "name" => "ask_human", "input" => %{"question" => "Proceed?"}}],
        stop_reason: "tool_use"
      }
    ])

    {:ok, run_id} =
      Norns.Subagents.Registry.send_message(account.id, subagent.id, "do the thing", conversation_key: "cancel-webhook")

    assert_receive {:run_webhook, %{event: "run.waiting"}}, 5000

    assert {:ok, %{status: "failed"}} = Norns.Runs.Cancel.cancel(Norns.Runs.get_run!(run_id))
    assert_receive {:run_webhook, %{event: "run.failed", body: body}}, 5000
    assert %{"run_id" => ^run_id, "error" => "Cancelled by user", "error_code" => "cancelled", "status" => "failed"} =
             Jason.decode!(body)

    orphan_id = orphan.id
    assert {:ok, %{status: "failed"}} = Norns.Runs.Cancel.cancel(orphan)
    assert_receive {:run_webhook, %{event: "run.failed", body: body}}, 5000
    assert %{"run_id" => ^orphan_id, "error" => "Cancelled by user", "error_code" => "cancelled", "trigger_type" => "schedule"} =
             Jason.decode!(body)
  end
end
