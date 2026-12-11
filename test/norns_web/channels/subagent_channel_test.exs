defmodule NornsWeb.SubagentChannelTest do
  use NornsWeb.ChannelCase, async: false

  alias NornsWeb.{SubagentSocket, SubagentChannel}

  setup do
    account = create_account()
    subagent = create_subagent(account)
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "test-key")
    token = key.token

    {:ok, socket} = connect(SubagentSocket, %{"token" => token})

    %{socket: socket, account: account, subagent: subagent}
  end

  describe "join" do
    test "joins agent channel successfully", %{socket: socket, subagent: subagent} do
      assert {:ok, _reply, _socket} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")
    end

    test "rejects join for non-existent agent", %{socket: socket} do
      assert {:error, %{reason: "not found"}} =
               subscribe_and_join(socket, SubagentChannel, "agent:999999")
    end
  end

  describe "PubSub forwarding" do
    test "forwards agent events to channel", %{socket: socket, subagent: subagent} do
      {:ok, _, _socket} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")

      # Simulate a subagent process broadcasting via PubSub
      Phoenix.PubSub.broadcast(Norns.PubSub, "agent:#{subagent.id}", {:llm_response, %{step: 1, content: "hello"}})

      assert_push "llm_response", %{step: 1, content: "hello"}
    end

    test "forwards completion events", %{socket: socket, subagent: subagent} do
      {:ok, _, _socket} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")

      Phoenix.PubSub.broadcast(Norns.PubSub, "agent:#{subagent.id}", {:completed, %{output: "done"}})

      assert_push "completed", %{output: "done"}
    end
  end

  describe "send_message" do
    test "auto-starts agent and accepts message", %{socket: socket, subagent: subagent} do
      {:ok, _, socket} = subscribe_and_join(socket, SubagentChannel, "agent:#{subagent.id}")

      ref = push(socket, "send_message", %{"content" => "hello"})
      assert_reply ref, :ok, %{}
    end
  end

  describe "socket authentication" do
    test "rejects connection without token" do
      assert :error = connect(SubagentSocket, %{})
    end

    test "rejects connection with invalid token" do
      assert :error = connect(SubagentSocket, %{"token" => "bad-token"})
    end
  end
end
