defmodule NornsWeb.ConversationController do
  use NornsWeb, :controller

  alias Norns.{Subagents, Conversations}
  alias Norns.Subagents.Registry, as: SubagentRegistry

  def index(conn, %{"subagent_id" => subagent_id}) do
    with {:ok, subagent} <- fetch_subagent(conn, subagent_id) do
      conversations = Conversations.list_conversations(subagent.id)
      json(conn, %{data: Enum.map(conversations, &NornsWeb.JSON.conversation/1)})
    end
  end

  def show(conn, %{"subagent_id" => subagent_id, "key" => key}) do
    with {:ok, subagent} <- fetch_subagent(conn, subagent_id),
         %{} = conversation <- Conversations.get_conversation_by_subagent_key(subagent.id, key) do
      json(conn, %{data: NornsWeb.JSON.conversation(conversation)})
    else
      nil -> conn |> put_status(404) |> json(%{error: "not found"})
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
    end
  end

  def delete(conn, %{"subagent_id" => subagent_id, "key" => key}) do
    account = conn.assigns.current_account

    with {:ok, subagent} <- fetch_subagent(conn, subagent_id),
         %{} = conversation <- Conversations.get_conversation_by_subagent_key(subagent.id, key),
         {:ok, _conversation} <- Conversations.delete_conversation(conversation) do
      # A deleted conversation should have no live process. One left running
      # holds the row it was started with, so the next message on the thread
      # routes into a process whose conversation is gone and 500s — the
      # thread stays wedged until the process ages out (issue #8). Stopping
      # it means the next message starts fresh and re-creates the row.
      SubagentRegistry.stop_subagent(account.id, subagent.id, key)

      json(conn, %{status: "deleted"})
    else
      nil -> conn |> put_status(404) |> json(%{error: "not found"})
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not found"})
    end
  end

  defp fetch_subagent(conn, id) do
    Subagents.fetch_subagent(conn.assigns.current_account.id, id, NornsWeb.AgentScope.agents(conn))
  end
end
