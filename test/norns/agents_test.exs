defmodule Norns.AgentsTest do
  use Norns.DataCase, async: true

  alias Norns.{Subagents, Agents, Runs, Accounts}
  alias Norns.Runs.{Introspection, RunWebhooks}
  alias Norns.Accounts.ApiKey

  setup do
    account = create_account()
    {:ok, agent} = Agents.create_agent(account.id, %{name: "GoodHype"})
    %{account: account, default: Agents.default_agent!(account.id), agent: agent}
  end

  defp run_for(subagent) do
    {:ok, run} = Runs.create_run(%{account_id: subagent.account_id, subagent_id: subagent.id, status: "completed", trigger_type: "message", input: %{"user_message" => "hi"}})
    run
  end

  test "a tenant starts with a default realm; a slug is made from the name", %{account: account, default: default, agent: agent} do
    assert default.slug == "default"
    assert agent.slug == "goodhype"
    assert Enum.map(Agents.list_agents(account.id), & &1.slug) == ["default", "goodhype"]
    assert Agents.resolve(account.id, "goodhype").id == agent.id
    assert Agents.resolve(account.id, to_string(agent.id)).id == agent.id
  end

  test "slugs are unique per tenant", %{account: account} do
    assert {:error, cs} = Agents.create_agent(account.id, %{name: "GoodHype"})
    assert %{slug: [_]} = errors_on(cs)
    assert {:ok, _} = Agents.create_agent(create_account().id, %{name: "GoodHype"})
  end

  test "an agent lands in the default realm unless told otherwise, and its runs follow it", %{account: account, default: default, agent: agent} do
    plain = create_subagent(account)
    scoped = create_subagent(account, %{agent_id: agent.id})

    assert plain.agent_id == default.id
    assert scoped.agent_id == agent.id
    assert run_for(scoped).agent_id == agent.id
  end

  test "an agent cannot point at another tenant's realm", %{agent: agent} do
    other = create_account()

    assert {:error, cs} =
             Subagents.create_subagent(%{account_id: other.id, agent_id: agent.id, name: "x", system_prompt: "p", status: "idle"})

    assert %{agent_id: ["does not exist"]} = errors_on(cs)
  end

  test "lookups narrow to a realm scope", %{account: account, agent: agent} do
    a = create_subagent(account, %{name: "fulla"})
    b = create_subagent(account, %{name: "coach", agent_id: agent.id})
    run_a = run_for(a)
    run_b = run_for(b)

    assert Enum.map(Subagents.list_subagents(account.id, [agent.id]), & &1.id) == [b.id]
    assert Subagents.get_subagent_by_name(account.id, "fulla", [agent.id]) == nil
    assert {:error, :not_found} = Subagents.fetch_subagent(account.id, a.id, [agent.id])
    assert {:ok, _} = Subagents.fetch_subagent(account.id, b.id, [agent.id])

    assert Enum.map(Runs.list_runs_for_account(account.id, agents: [agent.id]), & &1.id) == [run_b.id]
    assert {:error, :not_found} = Runs.fetch_run(account.id, run_a.id, [agent.id])

    # The subagent-facing built-ins: an agent's subagent cannot read another agent's runs.
    assert {:ok, %{"rows" => [%{"run_id" => id}]}} = Norns.History.Query.run(account.id, %{"from" => "runs"}, [agent.id])
    assert id == run_b.id
    assert {:ok, %{"rows" => []}} = Norns.History.Query.run(account.id, %{"from" => "runs", "where" => %{"agent_name" => "fulla"}}, [agent.id])
    assert {:error, "run_not_found"} = Introspection.inspect_run(account.id, run_a.id, [agent.id])
  end

  test "an empty agent is deleted, one with subagents is archived, never the default", %{account: account, default: default, agent: agent} do
    {:ok, empty} = Agents.create_agent(account.id, %{name: "Scratch"})
    assert {:ok, :deleted} = Agents.delete_agent(account.id, empty.id)
    assert Agents.get_agent(account.id, empty.id) == nil
    assert {:error, :default_agent} = Agents.delete_agent(account.id, default.id)

    sub = create_subagent(account, %{agent_id: agent.id})
    run = run_for(sub)

    assert {:ok, :archived} = Agents.delete_agent(account.id, "goodhype")

    # Out of lists and counts; the row, the subagent and the run stay.
    refute Enum.any?(Agents.list_agents(account.id), &(&1.id == agent.id))
    assert Enum.any?(Agents.list_all_agents(account.id), &(&1.id == agent.id))
    assert Agents.subagent_counts(account.id)[agent.id] == nil
    assert Agents.get_agent(account.id, agent.id).archived_at
    assert Norns.Subagents.get_subagent!(sub.id).archived_at
    assert Runs.get_run(run.id)
  end

  test "archiving an agent waits for its runs unless forced", %{account: account, agent: agent} do
    sub = create_subagent(account, %{agent_id: agent.id})
    {:ok, _} = Runs.create_run(%{subagent_id: sub.id, account_id: account.id, trigger_type: "message", input: %{}, status: "running"})

    assert {:error, :active_run} = Agents.archive_agent(account.id, agent.id)
    assert Agents.get_agent(account.id, agent.id).archived_at == nil
    assert :ok = Agents.archive_agent(account.id, agent.id, force: true)
    assert Agents.get_agent(account.id, agent.id).archived_at
  end

  test "run webhooks hear their own realm, and realm-less ones hear all", %{account: account, default: default, agent: agent} do
    {:ok, everywhere} = RunWebhooks.create_run_webhook(%{account_id: account.id, url: "https://a.example/hook"})
    {:ok, mine} = RunWebhooks.create_run_webhook(%{account_id: account.id, agent_id: agent.id, url: "https://b.example/hook"})

    assert Enum.map(RunWebhooks.subscribed(account.id, "run.completed", agent.id), & &1.id) == [everywhere.id, mine.id]
    assert Enum.map(RunWebhooks.subscribed(account.id, "run.completed", default.id), & &1.id) == [everywhere.id]

    assert Enum.map(RunWebhooks.list_run_webhooks(account.id, [agent.id]), & &1.id) == [mine.id]
    assert RunWebhooks.get_run_webhook(account.id, everywhere.id, [agent.id]) == nil
  end

  describe "api keys" do
    test "an api key over some realms, named by id or slug", %{account: account, agent: agent} do
      {:ok, key} = Accounts.create_api_key(account.id, %{name: "gh", scope: %{"kind" => "api", "agents" => ["goodhype"]}})

      assert "nrn_" <> _ = key.token
      assert ApiKey.agents(key) == [agent.id]
      assert {:ok, %{id: tid}, %ApiKey{}} = Accounts.authenticate(key.token)
      assert tid == account.id

      # Not the account's full power: the dashboard does not take it.
      assert :error = Accounts.get_account_by_api_key(key.token)
    end

    test "an api key over all realms is the tenant's full power", %{account: account} do
      {:ok, key} = Accounts.create_admin_key(account.id, "admin")
      assert ApiKey.full?(key)
      assert {:ok, %{id: tid}} = Accounts.get_account_by_api_key(key.token)
      assert tid == account.id
    end

    test "realms must exist in this tenant", %{account: account, agent: agent} do
      other = create_account()
      assert {:error, cs} = Accounts.create_api_key(other.id, %{name: "k", scope: %{"kind" => "api", "agents" => [agent.id]}})
      assert %{scope: ["agent not found"]} = errors_on(cs)

      assert {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: %{"kind" => "api", "agents" => []}})
      assert %{scope: [_]} = errors_on(cs)

      assert {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: %{"kind" => "api", "agents" => ["nope"]}})
      assert %{scope: [_]} = errors_on(cs)
    end

    test "a revoked api key stops authenticating", %{account: account} do
      {:ok, key} = Accounts.create_admin_key(account.id, "admin")
      assert :ok = Accounts.revoke_api_key(account.id, "admin")
      assert :error = Accounts.authenticate(key.token)
    end
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  test "restoring an agent brings back the subagents archived with it", %{account: account, agent: agent} do
    earlier = create_subagent(account, %{name: "retired-earlier", agent_id: agent.id})
    :ok = Subagents.archive(account.id, earlier.id)
    kept = create_subagent(account, %{name: "kept", agent_id: agent.id})
    clash = create_subagent(account, %{name: "clash", agent_id: agent.id})

    assert {:ok, :archived} = Agents.delete_agent(account.id, agent.id)
    assert [_] = Agents.list_archived_agents(account.id)

    # While the agent is archived, its subagents can't come back on their own.
    assert {:error, :agent_archived} = Subagents.restore(account.id, kept.id)

    # Someone else took one of the names in the meantime.
    create_subagent(account, %{name: "clash"})

    assert {:ok, %{restored: ["kept"], skipped: ["clash"]}} = Agents.restore_agent(account.id, "goodhype")
    assert Agents.get_agent(account.id, agent.id).archived_at == nil
    assert Subagents.get_subagent!(kept.id).archived_at == nil
    assert Subagents.get_subagent!(clash.id).archived_at
    assert Subagents.get_subagent!(earlier.id).archived_at

    assert {:error, :name_taken} = Subagents.restore(account.id, clash.id)
    assert {:ok, %{archived_at: nil}} = Subagents.restore(account.id, earlier.id)
  end

  test "an agent can be renamed; the default keeps its slug", %{account: account, default: default, agent: agent} do
    sub = create_subagent(account, %{agent_id: agent.id})

    assert {:ok, renamed} = Agents.update_agent(account.id, "goodhype", %{"name" => "pls", "slug" => "pls"})
    assert renamed.id == agent.id
    assert Agents.resolve(account.id, "pls").id == agent.id
    assert Agents.resolve(account.id, "goodhype") == nil
    assert Norns.Subagents.get_subagent!(sub.id).agent_id == agent.id

    assert {:ok, %{name: "Home", slug: "default"}} = Agents.update_agent(account.id, default.id, %{"name" => "Home"})
    assert {:error, :default_agent} = Agents.update_agent(account.id, default.id, %{"slug" => "home"})
    assert {:error, cs} = Agents.update_agent(account.id, "pls", %{"slug" => "default"})
    assert %{slug: [_]} = errors_on(cs)
  end
end
