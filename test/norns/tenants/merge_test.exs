defmodule Norns.Tenants.MergeTest do
  use Norns.DataCase, async: false

  import ExUnit.CaptureIO

  alias Norns.{Gards, Realms, Repo, Runs, Tenants}
  alias Norns.Runs.RunWebhooks
  alias Norns.Tenants.{ApiKey, Merge, Tenant}

  setup do
    mimir = create_tenant(%{name: "Anson", slug: "anson-1", api_keys: %{"legacy" => "legacy-mimir"}})
    fulla = create_tenant(%{name: "Fulla", slug: "fulla-1", api_keys: %{}})

    {:ok, mimir_key} = Tenants.create_admin_key(mimir.id, "norns")
    {:ok, fulla_key} = Tenants.create_admin_key(fulla.id, "norns")

    {:ok, extra} = Realms.create_realm(mimir.id, %{name: "Lab"})
    {:ok, lab_key} = Tenants.create_api_key(mimir.id, %{name: "lab", scope: %{"kind" => "api", "realms" => [extra.id]}})

    agent = create_agent(mimir, %{name: "mimir"})
    lab_agent = create_agent(mimir, %{name: "lab-agent", realm_id: extra.id})
    fulla_agent = create_agent(fulla, %{name: "fulla"})

    {:ok, run} =
      Runs.create_run(%{tenant_id: fulla.id, agent_id: fulla_agent.id, status: "completed", trigger_type: "message", input: %{}})

    {:ok, gard} = Gards.create_gard(%{tenant_id: fulla.id, name: "host", realms: "all"})

    {:ok, worker_key} =
      Tenants.create_api_key(fulla.id, %{name: "host-worker", scope: %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => ["tools"]}})

    {:ok, hook} = RunWebhooks.create_run_webhook(%{tenant_id: fulla.id, url: "https://fulla.example/hook"})

    %{
      mimir: mimir,
      fulla: fulla,
      extra: extra,
      tokens: %{mimir: mimir_key.token, fulla: fulla_key.token, lab: lab_key.token, worker: worker_key.token},
      agent: agent,
      lab_agent: lab_agent,
      fulla_agent: fulla_agent,
      run: run,
      gard: gard,
      hook: hook
    }
  end

  @sources [{"anson-1", "mimir"}, {"fulla-1", "fulla"}]

  test "a dry run reports and writes nothing", ctx do
    assert {:ok, report} = Merge.run("Deeptree", @sources)
    assert report.dry_run
    refute Map.has_key?(report, :key)
    assert Enum.map(report.sources, & &1.realm) == ["mimir", "fulla"]
    assert Merge.format({:ok, report}) =~ "DRY RUN"

    refute Tenants.get_tenant_by_slug("deeptree")
    assert Tenants.get_tenant_by_slug("anson-1")
    assert Repo.reload!(ctx.agent).tenant_id == ctx.mimir.id
    assert {:ok, %{id: id}, _} = Tenants.authenticate(ctx.tokens.fulla)
    assert id == ctx.fulla.id
  end

  test "a real run moves everything, keeps every token working, and narrows all-realm keys", ctx do
    assert {:ok, report} = Merge.run("Deeptree", @sources, dry_run: false)
    refute report.dry_run

    target = Tenants.get_tenant_by_slug("deeptree")
    assert target.name == "Deeptree"
    refute Repo.get(Tenant, ctx.mimir.id)
    refute Repo.get(Tenant, ctx.fulla.id)

    mimir_realm = Realms.get_realm_by_slug(target.id, "mimir")
    fulla_realm = Realms.get_realm_by_slug(target.id, "fulla")
    lab_realm = Realms.get_realm_by_slug(target.id, "mimir-lab")

    assert mimir_realm.name == "Mimir"
    assert lab_realm.id == ctx.extra.id
    assert Realms.default_realm!(target.id).id not in [mimir_realm.id, fulla_realm.id, lab_realm.id]

    # Rows follow, realm ids unchanged.
    assert %{tenant_id: t1, realm_id: r1} = Repo.reload!(ctx.agent)
    assert {t1, r1} == {target.id, mimir_realm.id}
    assert Repo.reload!(ctx.lab_agent).realm_id == lab_realm.id
    assert %{tenant_id: t2, realm_id: r2} = Repo.reload!(ctx.run)
    assert {t2, r2} == {target.id, fulla_realm.id}

    # Realm-less rows are pinned to their source.
    assert Repo.reload!(ctx.gard).realm_ids == [fulla_realm.id]
    assert Repo.reload!(ctx.hook).realm_id == fulla_realm.id

    # Every old token still authenticates, into the new tenant, over its old realms.
    assert {:ok, %{id: ^t1}, mk} = Tenants.authenticate(ctx.tokens.mimir)
    assert ApiKey.realms(mk) == Enum.sort([mimir_realm.id, lab_realm.id])
    assert mk.name == "mimir-norns"

    assert {:ok, %{id: ^t1}, fk} = Tenants.authenticate(ctx.tokens.fulla)
    assert ApiKey.realms(fk) == [fulla_realm.id]
    assert fk.name == "fulla-norns"

    assert {:ok, _, lk} = Tenants.authenticate(ctx.tokens.lab)
    assert ApiKey.realms(lk) == [lab_realm.id]

    assert {:ok, _, wk} = Tenants.authenticate(ctx.tokens.worker)
    assert ApiKey.gard_id(wk) == ctx.gard.id

    # The legacy map key moved into the table.
    assert {:ok, %{id: ^t1}, legacy} = Tenants.authenticate("legacy-mimir")
    assert legacy.name == "mimir-legacy"
    assert ApiKey.realms(legacy) == Enum.sort([mimir_realm.id, lab_realm.id])

    # Narrowed keys no longer open the dashboard; the new admin key does.
    assert :error = Tenants.get_tenant_by_api_key(ctx.tokens.fulla)
    assert {:ok, %{id: ^t1}} = Tenants.get_tenant_by_api_key(report.key)
  end

  test "names used in two sources stop the merge", ctx do
    create_agent(ctx.fulla, %{name: "mimir"})

    assert {:error, reason} = Merge.run("Deeptree", @sources, dry_run: false)
    assert reason =~ ~s(agents.name "mimir")
    refute Tenants.get_tenant_by_slug("deeptree")
  end

  test "bad input is refused" do
    assert {:error, "no tenant with slug \"nope\""} = Merge.run("Deeptree", [{"nope", "x"}])
    assert {:error, "two sources map to the same realm slug"} = Merge.run("Deeptree", [{"anson-1", "x"}, {"fulla-1", "x"}])
    assert {:error, _} = Merge.run("Deeptree", [{"anson-1", "default"}])
    assert {:error, _} = Merge.run("Fulla", [{"anson-1", "mimir"}], slug: "fulla-1")
  end

  test "the release task prints the report and the new key on a real run" do
    out =
      capture_io(fn ->
        send(self(), {:result, Norns.Release.merge_tenants("Deeptree", @sources, dry_run: false)})
      end)

    assert_received {:result, {:ok, %{key: key}}}
    assert out =~ "Merged."
    assert out =~ key
    assert out =~ "fulla-norns"
  end
end
