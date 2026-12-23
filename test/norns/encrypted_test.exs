defmodule Norns.EncryptedTest do
  use Norns.DataCase, async: false

  alias Norns.{Encrypted, Gards, Hooks}
  alias Norns.Runs.{RunWebhook, RunWebhooks}
  alias Norns.Workers.ServerlessWorker

  # The table's rows as Postgres holds them, bytes included.
  defp stored(table) do
    %{rows: rows} = Repo.query!("SELECT * FROM #{table}")
    rows |> List.flatten() |> Enum.filter(&is_binary/1)
  end

  defp refute_stored(table, secret), do: refute(Enum.any?(stored(table), &(&1 =~ secret)))

  test "no table holds a webhook secret or token in the clear" do
    account = create_account()
    subagent = create_subagent(account)

    {:ok, hook} =
      Hooks.create_hook(%{
        account_id: account.id,
        subagent_id: subagent.id,
        name: "gh",
        signature_type: "github",
        signing_secret: "their-signing-secret"
      })

    {:ok, webhook} = RunWebhooks.create_run_webhook(%{account_id: account.id, url: "https://hooks.example.com/"})
    {:ok, gard} = Gards.create_gard(%{account_id: account.id, name: "box"})

    worker =
      %ServerlessWorker{}
      |> ServerlessWorker.changeset(%{account_id: account.id, worker_id: "fn", wake_url: "https://fn.example.com/"})
      |> Repo.insert!()

    refute_stored("hooks", hook.token)
    refute_stored("hooks", "their-signing-secret")
    refute_stored("run_webhooks", webhook.secret)
    refute_stored("serverless_workers", worker.secret)
    refute_stored("gards", gard.claim_token)

    assert %{token: token, signing_secret: "their-signing-secret"} = Hooks.get_hook(account.id, hook.id)
    assert token == hook.token
    assert Repo.get!(RunWebhook, webhook.id).secret == webhook.secret
    assert Repo.get!(ServerlessWorker, worker.id).secret == worker.secret
    assert Gards.get_gard(account.id, gard.id).claim_token == nil
    refute inspect([hook, webhook, worker, gard]) =~ hook.token
  end

  test "an update keeps the token and secret" do
    account = create_account()
    {:ok, hook} = Hooks.create_hook(%{account_id: account.id, subagent_id: create_subagent(account).id, name: "h"})
    {:ok, updated} = Hooks.update_hook(hook, %{"name" => "renamed"})
    assert updated.token == hook.token

    {:ok, webhook} = RunWebhooks.create_run_webhook(%{account_id: account.id, url: "https://hooks.example.com/"})
    {:ok, updated} = RunWebhooks.update_run_webhook(webhook, %{enabled: false})
    assert updated.secret == webhook.secret
  end

  test "a secret from another vault key loads as nil, is not replaced, and signs nothing" do
    account = create_account()
    {:ok, webhook} = RunWebhooks.create_run_webhook(%{account_id: account.id, url: "https://hooks.example.com/"})
    previous = Application.get_env(:norns, :vault_key)
    Application.put_env(:norns, :vault_key, "another key")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:norns, :vault_key, previous),
        else: Application.delete_env(:norns, :vault_key)
    end)

    webhook = RunWebhooks.get_run_webhook(account.id, webhook.id)
    assert webhook.secret == nil
    assert {:ok, %{secret: nil}} = RunWebhooks.update_run_webhook(webhook, %{enabled: false})
    assert {:error, %RuntimeError{}} = RunWebhooks.deliver(webhook, "run.test", %{})

    assert {:error, "invalid_signature"} =
             Hooks.Signature.verify(%{signature_type: "github", signing_secret: nil}, "{}", [])
  end

  test "the same secret is stored differently each time" do
    {:ok, a} = Encrypted.dump("s")
    {:ok, b} = Encrypted.dump("s")
    assert a != b
    assert {:ok, "s"} = Encrypted.load(a)
  end
end
