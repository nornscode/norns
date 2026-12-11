defmodule Norns.ConversationsTest do
  use Norns.DataCase, async: true

  alias Norns.Conversations

  test "conversation CRUD and find_or_create helpers" do
    account = create_account()
    subagent = create_subagent(account)

    {:ok, conversation} =
      Conversations.create_conversation(%{
        subagent_id: subagent.id,
        account_id: account.id,
        key: "slack:C123",
        messages: [%{role: "user", content: "hello"}]
      })

    assert conversation.message_count == 1
    assert Conversations.get_conversation_by_subagent_key!(subagent.id, "slack:C123").id == conversation.id

    {:ok, same_conversation} =
      Conversations.find_or_create_conversation(subagent.id, account.id, "slack:C123")

    assert same_conversation.id == conversation.id

    {:ok, updated} =
      Conversations.update_conversation(conversation, %{
        messages: [
          %{role: "user", content: "hello"},
          %{role: "assistant", content: [%{"type" => "text", "text" => "hi"}]}
        ]
      })

    assert updated.message_count == 2
    assert updated.token_estimate > 0

    assert [listed] = Conversations.list_conversations(subagent.id)
    assert listed.id == updated.id

    assert {:ok, _deleted} = Conversations.delete_conversation(updated)
    assert Conversations.get_conversation(updated.id) == nil
  end
end
