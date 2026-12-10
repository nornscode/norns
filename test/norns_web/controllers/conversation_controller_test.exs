defmodule NornsWeb.ConversationControllerTest do
  use NornsWeb.ConnCase, async: false

  alias Norns.Subagents.Registry, as: SubagentRegistry
  alias Norns.Conversations

  setup %{conn: conn} do
    account = create_account()
    subagent = create_subagent(account)
    conn = authenticated_conn(conn, account)
    %{conn: conn, account: account, subagent: subagent}
  end

  describe "DELETE /api/v2/subagents/:id/conversations/:key" do
    # Issue #8: the row went away and the process holding it did not. Its
    # cached conversation then pointed at a deleted row, so the next message
    # on that thread 500'd and stayed wedged until the process aged out on
    # its own. A deleted conversation should have no live process.
    test "evicts the running process for that conversation", %{conn: conn, account: account, subagent: subagent} do
      key = "slack:C123:thread-1"
      {:ok, _conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, key)
      {:ok, _pid} = SubagentRegistry.start_conversation(subagent.id, account.id, key)

      assert SubagentRegistry.alive?(account.id, subagent.id, key)

      conn = delete(conn, "/api/v2/subagents/#{subagent.id}/conversations/#{key}")
      assert json_response(conn, 200)["status"] == "deleted"

      refute SubagentRegistry.alive?(account.id, subagent.id, key)
    end

    test "a thread can be used again after its conversation is deleted", %{conn: conn, account: account, subagent: subagent} do
      key = "slack:C123:thread-2"
      {:ok, _conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, key)
      {:ok, _pid} = SubagentRegistry.start_conversation(subagent.id, account.id, key)

      delete(conn, "/api/v2/subagents/#{subagent.id}/conversations/#{key}")

      # The next message starts a fresh process and re-creates the row,
      # rather than routing into one holding a conversation that is gone.
      {:ok, _pid} = SubagentRegistry.start_conversation(subagent.id, account.id, key)
      assert SubagentRegistry.alive?(account.id, subagent.id, key)
    end

    test "deleting a conversation with no live process still deletes it", %{conn: conn, account: account, subagent: subagent} do
      key = "no-process"
      {:ok, _conversation} = Conversations.find_or_create_conversation(subagent.id, account.id, key)

      conn = delete(conn, "/api/v2/subagents/#{subagent.id}/conversations/#{key}")

      assert json_response(conn, 200)["status"] == "deleted"
      assert Conversations.get_conversation_by_subagent_key(subagent.id, key) == nil
    end
  end
end
