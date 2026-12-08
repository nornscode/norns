defmodule Norns.RealmsTest do
  use Norns.DataCase, async: true

  alias Norns.{Agents, Realms, Runs, Tenants}
  alias Norns.Runs.{Introspection, RunWebhooks}
  alias Norns.Tenants.ApiKey

  setup do
    tenant = create_tenant()
    {:ok, realm} = Realms.create_realm(tenant.id, %{name: "GoodHype"})
    %{tenant: tenant, default: Realms.default_realm!(tenant.id), realm: realm}
  end

  defp run_for(agent) do
    {:ok, run} = Runs.create_run(%{tenant_id: agent.tenant_id, agent_id: agent.id, status: "completed", trigger_type: "message", input: %{"user_message" => "hi"}})
    run
  end

  test "a tenant starts with a default realm; a slug is made from the name", %{tenant: tenant, default: default, realm: realm} do
    assert default.slug == "default"
    assert realm.slug == "goodhype"
    assert Enum.map(Realms.list_realms(tenant.id), & &1.slug) == ["default", "goodhype"]
    assert Realms.resolve(tenant.id, "goodhype").id == realm.id
    assert Realms.resolve(tenant.id, to_string(realm.id)).id == realm.id
  end

  test "slugs are unique per tenant", %{tenant: tenant} do
    assert {:error, cs} = Realms.create_realm(tenant.id, %{name: "GoodHype"})
    assert %{slug: [_]} = errors_on(cs)
    assert {:ok, _} = Realms.create_realm(create_tenant().id, %{name: "GoodHype"})
  end

  test "an agent lands in the default realm unless told otherwise, and its runs follow it", %{tenant: tenant, default: default, realm: realm} do
    plain = create_agent(tenant)
    scoped = create_agent(tenant, %{realm_id: realm.id})

    assert plain.realm_id == default.id
    assert scoped.realm_id == realm.id
    assert run_for(scoped).realm_id == realm.id
  end

  test "an agent cannot point at another tenant's realm", %{realm: realm} do
    other = create_tenant()

    assert {:error, cs} =
             Agents.create_agent(%{tenant_id: other.id, realm_id: realm.id, name: "x", system_prompt: "p", status: "idle"})

    assert %{realm_id: ["does not exist"]} = errors_on(cs)
  end

  test "lookups narrow to a realm scope", %{tenant: tenant, realm: realm} do
    a = create_agent(tenant, %{name: "fulla"})
    b = create_agent(tenant, %{name: "coach", realm_id: realm.id})
    run_a = run_for(a)
    run_b = run_for(b)

    assert Enum.map(Agents.list_agents(tenant.id, [realm.id]), & &1.id) == [b.id]
    assert Agents.get_agent_by_name(tenant.id, "fulla", [realm.id]) == nil
    assert {:error, :not_found} = Agents.fetch_agent(tenant.id, a.id, [realm.id])
    assert {:ok, _} = Agents.fetch_agent(tenant.id, b.id, [realm.id])

    assert Enum.map(Runs.list_runs_for_tenant(tenant.id, realms: [realm.id]), & &1.id) == [run_b.id]
    assert {:error, :not_found} = Runs.fetch_run(tenant.id, run_a.id, [realm.id])

    # The agent-facing built-ins: a realm's agent cannot read another realm's runs.
    assert {:ok, [%{"run_id" => id}]} = Introspection.list_runs(tenant.id, %{}, [realm.id])
    assert id == run_b.id
    assert {:error, "unknown_agent"} = Introspection.list_runs(tenant.id, %{"agent_name" => "fulla"}, [realm.id])
    assert {:error, "run_not_found"} = Introspection.inspect_run(tenant.id, run_a.id, [realm.id])
  end

  test "a realm can be deleted only when empty, and never the default", %{tenant: tenant, default: default, realm: realm} do
    {:ok, empty} = Realms.create_realm(tenant.id, %{name: "Scratch"})
    assert {:ok, _} = Realms.delete_realm(tenant.id, empty.id)
    assert {:error, :default_realm} = Realms.delete_realm(tenant.id, default.id)

    create_agent(tenant, %{realm_id: realm.id})
    assert {:error, :not_empty} = Realms.delete_realm(tenant.id, "goodhype")
  end

  test "run webhooks hear their own realm, and realm-less ones hear all", %{tenant: tenant, default: default, realm: realm} do
    {:ok, everywhere} = RunWebhooks.create_run_webhook(%{tenant_id: tenant.id, url: "https://a.example/hook"})
    {:ok, mine} = RunWebhooks.create_run_webhook(%{tenant_id: tenant.id, realm_id: realm.id, url: "https://b.example/hook"})

    assert Enum.map(RunWebhooks.subscribed(tenant.id, "run.completed", realm.id), & &1.id) == [everywhere.id, mine.id]
    assert Enum.map(RunWebhooks.subscribed(tenant.id, "run.completed", default.id), & &1.id) == [everywhere.id]

    assert Enum.map(RunWebhooks.list_run_webhooks(tenant.id, [realm.id]), & &1.id) == [mine.id]
    assert RunWebhooks.get_run_webhook(tenant.id, everywhere.id, [realm.id]) == nil
  end

  describe "api keys" do
    test "an api key over some realms, named by id or slug", %{tenant: tenant, realm: realm} do
      {:ok, key} = Tenants.create_api_key(tenant.id, %{name: "gh", scope: %{"kind" => "api", "realms" => ["goodhype"]}})

      assert "nrn_" <> _ = key.token
      assert ApiKey.realms(key) == [realm.id]
      assert {:ok, %{id: tid}, %ApiKey{}} = Tenants.authenticate(key.token)
      assert tid == tenant.id

      # Not the tenant's full power: the dashboard does not take it.
      assert :error = Tenants.get_tenant_by_api_key(key.token)
    end

    test "an api key over all realms is the tenant's full power", %{tenant: tenant} do
      {:ok, key} = Tenants.create_admin_key(tenant.id, "admin")
      assert ApiKey.full?(key)
      assert {:ok, %{id: tid}} = Tenants.get_tenant_by_api_key(key.token)
      assert tid == tenant.id
    end

    test "realms must exist in this tenant", %{tenant: tenant, realm: realm} do
      other = create_tenant()
      assert {:error, cs} = Tenants.create_api_key(other.id, %{name: "k", scope: %{"kind" => "api", "realms" => [realm.id]}})
      assert %{scope: ["realm not found"]} = errors_on(cs)

      assert {:error, cs} = Tenants.create_api_key(tenant.id, %{name: "k", scope: %{"kind" => "api", "realms" => []}})
      assert %{scope: [_]} = errors_on(cs)

      assert {:error, cs} = Tenants.create_api_key(tenant.id, %{name: "k", scope: %{"kind" => "api", "realms" => ["nope"]}})
      assert %{scope: [_]} = errors_on(cs)
    end

    test "a revoked api key stops authenticating", %{tenant: tenant} do
      {:ok, key} = Tenants.create_admin_key(tenant.id, "admin")
      assert :ok = Tenants.revoke_api_key(tenant.id, "admin")
      assert :error = Tenants.authenticate(key.token)
    end
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
