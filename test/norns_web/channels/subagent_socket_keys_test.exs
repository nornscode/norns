defmodule NornsWeb.SubagentSocketKeysTest do
  @moduledoc "Which keys open the subagent socket, and naming a person on it."

  use NornsWeb.ChannelCase, async: false

  alias Norns.{Accounts, Agents}
  alias Norns.TestWorker.LLM
  alias NornsWeb.{SubagentChannel, SubagentSocket}

  setup do
    account = create_account()
    {:ok, agent} = Agents.create_agent(account.id, %{name: "Builder"})
    subagent = create_subagent(account, %{agent_id: agent.id})

    {:ok, app_key} =
      Accounts.create_api_key(account.id, %{
        name: "builder-app",
        scope: %{"kind" => "api", "agents" => [agent.id], "acts_for_people" => true}
      })

    %{account: account, subagent: subagent, app_key: app_key}
  end

  test "the socket takes a caller from such a key", %{app_key: key, account: account, subagent: subagent} do
    LLM.set_responses([%{content: [%{"type" => "text", "text" => "ok"}], stop_reason: "end_turn"}])

    {:ok, socket} = connect(SubagentSocket, %{"token" => key.token})
    {:ok, _, socket} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")

    ref = push(socket, "send_message", %{"content" => "hi", "caller" => %{"id" => "user_7"}})
    assert_reply ref, :ok, %{run_id: run_id}

    assert %{"kind" => "person", "id" => "builder-app:user_7", "via" => "socket"} = Norns.Runs.get_run!(run_id).caller

    Process.sleep(100)
    Norns.Subagents.Registry.stop_subagent(account.id, subagent.id)
  end

  test "the socket refuses a caller from any other key", %{account: account, subagent: subagent} do
    {:ok, key} = Accounts.create_admin_key(account.id, "admin")
    {:ok, socket} = connect(SubagentSocket, %{"token" => key.token})
    {:ok, _, socket} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")

    ref = push(socket, "send_message", %{"content" => "hi", "caller" => %{"id" => "user_7"}})
    assert_reply ref, :error, %{reason: "this key may not name a caller"}
  end

  test "a creator key with no Agents yet connects, and joins the ones it makes later", %{account: account} do
    {:ok, key} = Accounts.create_api_key(account.id, %{name: "maker", scope: %{"kind" => "api", "agents" => "created"}})
    {:ok, socket} = connect(SubagentSocket, %{"token" => key.token})

    {:ok, agent} = Agents.create_agent(account.id, %{name: "Made later"}, created_by_key_id: key.id)
    subagent = create_subagent(account, %{agent_id: agent.id})
    other = create_subagent(account)

    assert {:ok, _, _} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")
    assert {:error, %{reason: "not found"}} = subscribe_and_join(socket, SubagentChannel, "agent:#{other.id}")
  end

  test "revoking the key ends what it has open", %{account: account, subagent: subagent, app_key: key} do
    {:ok, socket} = connect(SubagentSocket, %{"token" => key.token})
    {:ok, _, joined} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")
    Process.unlink(joined.channel_pid)
    ref = Process.monitor(joined.channel_pid)

    :ok = Accounts.revoke_api_key(account.id, key.name)
    assert_push "key_revoked", %{}
    assert_receive {:DOWN, ^ref, :process, _, :normal}

    assert {:error, %{reason: "key_revoked"}} =
             subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")
  end

  test "a worker key still can't open the subagent socket", %{account: account} do
    {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "g"})

    {:ok, key} =
      Accounts.create_api_key(account.id, %{name: "w", scope: %{"kind" => "worker", "gard_id" => gard.id, "capabilities" => ["tools"]}})

    assert :error = connect(SubagentSocket, %{"token" => key.token})
  end
end
