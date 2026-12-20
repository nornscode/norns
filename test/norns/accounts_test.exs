defmodule Norns.AccountsTest do
  use Norns.DataCase, async: true

  alias Norns.{Gards, Accounts}
  alias Norns.Accounts.ApiKey

  test "create_tenant/1 with valid attrs" do
    {:ok, account} = Accounts.create_account(%{name: "Acme", slug: "acme"})
    assert account.name == "Acme"
    assert account.slug == "acme"
  end

  test "create_tenant/1 enforces unique slug" do
    {:ok, _} = Accounts.create_account(%{name: "A", slug: "dup"})
    {:error, changeset} = Accounts.create_account(%{name: "B", slug: "dup"})
    assert {"has already been taken", _} = changeset.errors[:slug]
  end

  test "ensure_default_tenant/0 creates and returns idempotently" do
    {:ok, t1} = Accounts.ensure_default_account()
    {:ok, t2} = Accounts.ensure_default_account()
    assert t1.id == t2.id
    assert t1.slug == "default"
  end

  test "a key's token is stored only as its hash, and authenticates by it" do
    account = create_account()
    {:ok, key} = Accounts.create_admin_key(account.id, "admin")
    assert "nrn_" <> _ = key.token

    stored = Norns.Repo.get!(Norns.Accounts.ApiKey, key.id)
    assert stored.token == nil
    assert stored.token_hash == :crypto.hash(:sha256, key.token)

    %{rows: [[columns]]} =
      Ecto.Adapters.SQL.query!(Norns.Repo, "SELECT array_agg(column_name::text) FROM information_schema.columns WHERE table_name = 'api_keys'")

    refute "token" in columns

    assert {:ok, %{id: id}, %{id: key_id}} = Accounts.authenticate(key.token)
    assert id == account.id and key_id == key.id
    assert Accounts.authenticate("nrn_wrong") == :error

    # An operator-chosen token (NORNS_DEFAULT_ACCOUNT_KEY) is hashed the same way.
    {:ok, chosen} = Accounts.create_admin_key(account.id, "boot", token: "nrn_chosen-by-operator")
    assert {:ok, _, %{id: chosen_id}} = Accounts.authenticate("nrn_chosen-by-operator")
    assert chosen_id == chosen.id
  end

  describe "scoped keys" do
    setup do
      account = create_account()
      {:ok, gard} = Gards.create_gard(%{account_id: account.id, name: "box"})
      %{account: account, gard: gard}
    end

    defp worker_scope(gard, caps \\ ["tools"]) do
      %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => caps}
    end

    test "a worker key is issued with a server-made token and a normalised scope", %{account: account, gard: gard} do
      {:ok, key} =
        Accounts.create_api_key(account.id, %{
          name: "box-worker",
          scope: %{kind: "worker", gard_id: to_string(gard.id), capabilities: [:tools, "tools"]}
        })

      assert "nrnw_" <> _ = key.token
      assert key.scope == %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => ["tools"]}
      assert ApiKey.gard_id(key) == gard.id
      assert ApiKey.capabilities(key) == [:tools]
    end

    test "the scope must name a kind, a live gard of this tenant, and known capabilities", %{account: account, gard: gard} do
      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: %{"kind" => "admin", "gard_id" => gard.id, "capabilities" => ["tools"]}})
      assert %{scope: [msg]} = errors_on(cs)
      assert msg =~ "kind"

      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: %{"kind" => "worker", "capabilities" => ["tools"]}})
      assert %{scope: ["gard_id is required"]} = errors_on(cs)

      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: Map.put(worker_scope(gard), "capabilities", ["shell"])})
      assert %{scope: [msg]} = errors_on(cs)
      assert msg =~ "capabilities"

      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: worker_scope(gard, [])})
      assert %{scope: [_]} = errors_on(cs)

      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: Map.put(worker_scope(gard), "gard_id", gard.id + 100_000)})
      assert %{scope: ["gard not found"]} = errors_on(cs)

      other = create_account()
      {:error, cs} = Accounts.create_api_key(other.id, %{name: "k", scope: worker_scope(gard)})
      assert %{scope: ["gard not found"]} = errors_on(cs)

      :ok = Gards.destroy(account.id, gard.id)
      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: worker_scope(gard)})
      assert %{scope: ["gard is destroyed"]} = errors_on(cs)
    end

    test "names are unique per tenant", %{account: account, gard: gard} do
      {:ok, _} = Accounts.create_api_key(account.id, %{name: "k", scope: worker_scope(gard)})
      {:error, cs} = Accounts.create_api_key(account.id, %{name: "k", scope: worker_scope(gard)})
      assert %{account_id: [_]} = errors_on(cs)
    end

    test "authenticate/1 tells a tenant key from a scoped one; the tenant lookup knows only tenant keys", %{account: account, gard: gard} do
      {:ok, key} = Accounts.create_api_key(account.id, %{name: "k", scope: worker_scope(gard)})
      {:ok, admin} = Accounts.create_admin_key(account.id, "admin")

      assert {:ok, %{id: tid}, %ApiKey{}} = Accounts.authenticate(admin.token)
      assert tid == account.id
      assert {:ok, %{id: ^tid}} = Accounts.get_account_by_api_key(admin.token)

      assert {:ok, %{id: ^tid}, %ApiKey{id: key_id}} = Accounts.authenticate(key.token)
      assert key_id == key.id

      assert :error = Accounts.authenticate("nrnw_nope")

      # The dashboard session and the subagent socket resolve through this, so a
      # scoped key opens neither without them knowing scoped keys exist.
      assert :error = Accounts.get_account_by_api_key(key.token)
    end

    test "revoking a key drops it, tells its connections, and is a 404 the second time", %{account: account, gard: gard} do
      {:ok, key} = Accounts.create_api_key(account.id, %{name: "k", scope: worker_scope(gard)})
      Phoenix.PubSub.subscribe(Norns.PubSub, Accounts.api_key_topic(key))

      assert Accounts.api_key_live?(key)
      assert :ok = Accounts.revoke_api_key(account.id, "k")
      assert_receive {:api_key_revoked, id}
      assert id == key.id

      refute Accounts.api_key_live?(key)
      assert :error = Accounts.authenticate(key.token)
      assert {:error, :not_found} = Accounts.revoke_api_key(account.id, "k")
    end

    test "destroying the gard revokes every key scoped to it and no other", %{account: account, gard: gard} do
      {:ok, other_gard} = Gards.create_gard(%{account_id: account.id, name: "other"})
      {:ok, a} = Accounts.create_api_key(account.id, %{name: "a", scope: worker_scope(gard)})
      {:ok, b} = Accounts.create_api_key(account.id, %{name: "b", scope: worker_scope(gard, ["llm"])})
      {:ok, c} = Accounts.create_api_key(account.id, %{name: "c", scope: worker_scope(other_gard)})
      Phoenix.PubSub.subscribe(Norns.PubSub, Accounts.api_key_topic(a))

      :ok = Gards.destroy(account.id, gard.id)

      assert_receive {:api_key_revoked, _}
      assert Enum.map(Accounts.list_api_keys(account.id), & &1.name) == ["c"]
      assert :error = Accounts.authenticate(a.token)
      assert :error = Accounts.authenticate(b.token)
      assert {:ok, _, %ApiKey{}} = Accounts.authenticate(c.token)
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
