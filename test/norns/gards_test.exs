defmodule Norns.GardsTest do
  use Norns.DataCase, async: false

  alias Norns.{Gards, Runs}
  alias Norns.Tools.Idempotency

  setup do
    %{account: create_account()}
  end

  defp create_gard(account, attrs \\ %{}) do
    {:ok, gard} = Gards.create_gard(Map.merge(%{account_id: account.id, name: "test-gard"}, attrs))
    gard
  end

  describe "create_gard/1" do
    test "generates a server-side claim token and starts pending", %{account: account} do
      gard = create_gard(account)

      assert gard.status == "pending"
      assert is_binary(gard.claim_token)
      # 32 bytes, url-base64, no padding
      assert String.length(gard.claim_token) == 43
    end
  end

  describe "agents" do
    test "a gard serves the default realm unless told otherwise", %{account: account} do
      default = Norns.Agents.default_agent!(account.id)
      {:ok, goodhype} = Norns.Agents.create_agent(account.id, %{name: "GoodHype"})

      gard = create_gard(account)
      assert gard.agent_ids == [default.id]
      assert Gards.get_gard_for_agent(account.id, gard.id, default.id)
      refute Gards.get_gard_for_agent(account.id, gard.id, goodhype.id)

      shared = create_gard(account, %{agents: "all"})
      assert shared.agent_ids == nil
      assert Gards.get_gard_for_agent(account.id, shared.id, goodhype.id)

      gh = create_gard(account, %{agents: ["goodhype"]})
      assert gh.agent_ids == [goodhype.id]

      assert {:error, changeset} = Gards.create_gard(%{account_id: account.id, agents: ["nope"]})
      assert {"agent not found", _} = changeset.errors[:agents]
    end
  end

  describe "claim/3" do
    test "a valid token claims a pending gard", %{account: account} do
      gard = create_gard(account)

      assert Gards.claim(account.id, gard.id, gard.claim_token) == :ok
      assert Gards.get_gard(account.id, gard.id).status == "ready"
    end

    test "only one of two claimants wins", %{account: account} do
      gard = create_gard(account)

      assert Gards.claim(account.id, gard.id, gard.claim_token) == :ok
      assert Gards.claim(account.id, gard.id, gard.claim_token) == {:error, :already_claimed}
    end

    test "a wrong token is rejected", %{account: account} do
      gard = create_gard(account)
      assert Gards.claim(account.id, gard.id, "wrong") == {:error, :invalid_claim_token}
      assert Gards.claim(account.id, gard.id, nil) == {:error, :invalid_claim_token}
    end

    test "claims are tenant-scoped", %{account: account} do
      other = create_account()
      gard = create_gard(account)

      assert Gards.claim(other.id, gard.id, gard.claim_token) == {:error, :not_found}
    end

    test "a destroyed gard cannot be claimed", %{account: account} do
      gard = create_gard(account)
      :ok = Gards.destroy(account.id, gard.id)

      assert Gards.claim(account.id, gard.id, gard.claim_token) == {:error, :gard_destroyed}
    end

    test "a disconnected gard can be reclaimed", %{account: account} do
      gard = create_gard(account)
      :ok = Gards.claim(account.id, gard.id, gard.claim_token)
      :ok = Gards.mark_disconnected(account.id, gard.id)

      assert Gards.claim(account.id, gard.id, gard.claim_token) == :ok
      assert Gards.get_gard(account.id, gard.id).status == "ready"
    end
  end

  describe "mark_disconnected/2" do
    test "is idempotent — both disconnect paths can fire", %{account: account} do
      gard = create_gard(account)
      :ok = Gards.claim(account.id, gard.id, gard.claim_token)

      assert Gards.mark_disconnected(account.id, gard.id) == :ok
      assert Gards.mark_disconnected(account.id, gard.id) == :ok
      assert Gards.get_gard(account.id, gard.id).status == "disconnected"
    end

    test "does not resurrect a destroyed gard", %{account: account} do
      gard = create_gard(account)
      :ok = Gards.destroy(account.id, gard.id)
      :ok = Gards.mark_disconnected(account.id, gard.id)

      assert Gards.get_gard(account.id, gard.id).status == "destroyed"
    end
  end

  describe "destroy/3" do
    test "soft-deletes and removes ports; the row survives for run FKs", %{account: account} do
      gard = create_gard(account)
      {:ok, _} = Gards.register_port(gard.id, %{"internal_port" => 3000, "url" => "http://localhost:3000"})

      subagent = create_subagent(account)

      {:ok, run} =
        Runs.create_run(%{
          account_id: account.id,
          subagent_id: subagent.id,
          trigger_type: "message",
          status: "completed",
          gard_id: gard.id
        })

      assert Gards.destroy(account.id, gard.id) == :ok
      assert Gards.get_gard(account.id, gard.id).status == "destroyed"
      assert Gards.list_ports(gard.id) == []
      assert Runs.get_run!(run.id).gard_id == gard.id
    end

    test "refuses while a run is active, unless forced", %{account: account} do
      gard = create_gard(account)
      subagent = create_subagent(account)

      {:ok, _run} =
        Runs.create_run(%{
          account_id: account.id,
          subagent_id: subagent.id,
          trigger_type: "message",
          status: "running",
          gard_id: gard.id
        })

      assert Gards.destroy(account.id, gard.id) == {:error, :active_run}
      assert Gards.destroy(account.id, gard.id, force: true) == :ok
    end
  end

  describe "ports" do
    test "registers and lists ports with valid schemes", %{account: account} do
      gard = create_gard(account)

      {:ok, port} =
        Gards.register_port(gard.id, %{
          "internal_port" => 3000,
          "url" => "https://abc-3000.tunnel.dev",
          "name" => "react"
        })

      assert port.protocol == "http"
      assert [%{internal_port: 3000}] = Gards.list_ports(gard.id)
    end

    test "rejects dangerous URL schemes", %{account: account} do
      gard = create_gard(account)

      assert {:error, changeset} =
               Gards.register_port(gard.id, %{
                 "internal_port" => 3000,
                 "url" => "javascript:alert(1)"
               })

      assert Keyword.has_key?(changeset.errors, :url)
    end

    test "rejects out-of-range ports", %{account: account} do
      gard = create_gard(account)

      assert {:error, _} = Gards.register_port(gard.id, %{"internal_port" => 0})
      assert {:error, _} = Gards.register_port(gard.id, %{"internal_port" => 70_000})
    end
  end

  describe "idempotency keys" do
    test "the gard rides in the key; no-gard keys keep the historical shape" do
      assert Idempotency.key(1, 2, "tc_1", "write_file") ==
               "run:1:step:2:tool:tc_1:name:write_file"

      assert Idempotency.key(1, 2, "tc_1", "write_file", 7) ==
               "run:1:step:2:tool:tc_1:name:write_file:gard:7"
    end

    test "context derives the gard from the run" do
      tool = %Norns.Tools.Tool{
        name: "write_file",
        description: "",
        input_schema: %{},
        side_effect?: true
      }

      tc = %{"id" => "tc_1", "name" => "write_file", "arguments" => %{}}

      ctx = Idempotency.context(%{id: 1, gard_id: 7}, 2, tc, tool)
      assert ctx.idempotency_key == "run:1:step:2:tool:tc_1:name:write_file:gard:7"

      ctx = Idempotency.context(%{id: 1, gard_id: nil}, 2, tc, tool)
      assert ctx.idempotency_key == "run:1:step:2:tool:tc_1:name:write_file"
    end
  end
end
