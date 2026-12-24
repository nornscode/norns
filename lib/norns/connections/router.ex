defmodule Norns.Connections.Router do
  @moduledoc """
  Inbound: a gateway hands core one message from a connection, in one shape
  whatever the service:

      %{"id" => "1700000000.000100",        # the service's message id; drops redeliveries
        "chat" => "C0123",                  # where it was said (required)
        "chat_name" => "#eng",              # optional, for matching and the log
        "thread" => "1700000000.000100",    # optional; the connector decides threading
        "dm" => false, "mentioned" => true,
        "sender" => %{"id" => "U0456", "name" => "Anson"},
        "subject" => "Last night",          # optional; an email's subject
        "text" => "what broke last night?"}

  Core finds the channel, across the account's live Agents, that names this
  connection and whose `match` fits; when several fit, the one with the
  most match rules wins, then the lower agent id, then the channel name:

    * `dm` — true: direct messages only; false: never direct messages
    * `chats` — the chat's id or name is one of these
    * `mention` — true: the bot was mentioned (a DM counts)
    * `senders` — the sender's id is one of these

  The message goes to that channel's `subagent`, in a conversation keyed by
  the connection and the chat, and the thread when there is one (a
  channel's `conversation` can be `"chat"`, `"thread"` (default) or
  `"sender"`). A conversation parked on `ask_human` takes the message as the
  answer; one mid-run takes it as an interjection; otherwise it starts a
  run. The run's origin records the connection, channel and sender, which
  is where `Norns.Connections.Outbound` sends the reply. The text the
  subagent gets starts with a line naming the service, the connection and
  the chat (`[Slack via deeptree-slack, in #eng]`), and in a chat that is
  not a DM the sender's name goes before the text, so the model knows
  where it is and who is talking. On a service where a chat message is the
  wrong shape, a second line says how the answer should read
  (`Norns.Connections.Catalog.style/1`).

  A message no channel matches is kept as `unrouted`; one the conversation
  cannot take yet is kept as `queued` and sent when the run ends.
  """

  require Logger

  alias Norns.Connections
  alias Norns.Connections.{Connection, Message}
  alias Norns.Subagents.Registry
  alias Norns.Repo

  import Ecto.Query

  @doc """
  Route one inbound message. `{:ok, %{status: status, run_id: id | nil,
  message_id: id}}`, `{:ok, %{status: "duplicate"}}` for a redelivery, or
  `{:error, reason}` for a message missing its chat.
  """
  def inbound(%Connection{} = connection, %{} = raw) do
    with {:ok, msg} <- normalize(raw) do
      case Connections.record_message(%{
             account_id: connection.account_id,
             connection_id: connection.id,
             direction: "in",
             status: "received",
             external_id: msg["id"],
             address: address(msg),
             text: msg["text"]
           }) do
        {:ok, message} ->
          route(connection, message, msg)

        {:error, %Ecto.Changeset{errors: errors}} ->
          if Keyword.has_key?(errors, :external_id),
            do: {:ok, %{status: "duplicate", run_id: nil, message_id: nil}},
            else: {:error, :invalid}
      end
    end
  end

  @doc """
  Send the oldest message queued on a conversation, once its run has ended.
  Called by `Norns.Connections.Outbound`.
  """
  def flush(connection_id, conversation_key) do
    query =
      from(m in Message,
        where:
          m.connection_id == ^connection_id and m.direction == "in" and m.status == "queued" and
            m.conversation_key == ^conversation_key,
        order_by: [asc: m.id],
        limit: 1
      )

    with %Message{} = message <- Repo.one(query),
         %Connection{} = connection <- Repo.get(Connection, connection_id) do
      route(connection, message, Map.merge(message.address, %{"text" => message.text}))
    else
      _ -> :ok
    end
  end

  # ---------------------------------------------------------------- routing

  defp route(connection, message, msg) do
    case match(connection, msg) do
      nil ->
        finish(message, %{status: "unrouted"})

      {agent, channel, subagent} ->
        key = conversation_key(connection, channel, msg)

        attrs = %{
          agent_id: agent.id,
          subagent_id: subagent.id,
          channel: channel["name"],
          conversation_key: key
        }

        opts = [
          conversation_key: key,
          interject: true,
          trigger_type: "channel",
          origin: origin(connection, channel, msg)
        ]

        case Registry.send_message(connection.account_id, subagent.id, content(connection, msg), opts) do
          {:ok, run_id} ->
            finish(message, Map.merge(attrs, %{status: "started", run_id: run_id}))

          # Busy: sent when the conversation's run ends (Outbound). Paused:
          # sent when the Agent resumes (Norns.Agents.Control).
          {:error, reason} when reason in [:busy, :agent_paused] ->
            finish(message, Map.put(attrs, :status, "queued"))

          {:error, reason} ->
            Logger.warning("Connection #{connection.name}: message refused: #{inspect(reason)}")
            finish(message, Map.merge(attrs, %{status: "refused", detail: inspect(reason)}))
        end
    end
  end

  defp finish(message, attrs) do
    {:ok, message} = Connections.update_message(message, attrs)
    {:ok, %{status: message.status, run_id: message.run_id, message_id: message.id}}
  end

  @doc false
  def match(%Connection{} = connection, msg) do
    connection
    |> Connections.bindings()
    |> Enum.sort_by(fn %{agent: agent, channel: channel} ->
      {-map_size(channel["match"] || %{}), agent.id, channel["name"]}
    end)
    |> Enum.find_value(fn %{agent: agent, channel: channel} ->
      with true <- matches?(channel["match"] || %{}, msg),
           %{} = subagent <- subagent(agent, channel["subagent"]) do
        {agent, channel, subagent}
      else
        _ -> nil
      end
    end)
  end

  defp subagent(_agent, nil), do: nil

  defp subagent(agent, name) do
    Repo.one(
      from(s in Norns.Subagents.Subagent,
        where: s.agent_id == ^agent.id and s.name == ^name and is_nil(s.archived_at)
      )
    )
  end

  defp matches?(rules, msg) do
    Enum.all?(rules, fn
      {"dm", want} when is_boolean(want) ->
        msg["dm"] == want

      {"mention", true} ->
        msg["mentioned"] == true or msg["dm"] == true

      {"chats", chats} when is_list(chats) ->
        msg["chat"] in chats or (msg["chat_name"] != nil and msg["chat_name"] in chats)

      {"senders", ids} when is_list(ids) ->
        get_in(msg, ["sender", "id"]) in ids

      _ ->
        true
    end)
  end

  defp conversation_key(connection, channel, msg) do
    base = "#{connection.name}:#{msg["chat"]}"

    case channel["conversation"] do
      "chat" -> base
      "sender" -> "#{base}:#{get_in(msg, ["sender", "id"])}"
      _ -> if msg["thread"], do: "#{base}:#{msg["thread"]}", else: base
    end
  end

  defp origin(connection, channel, msg) do
    %{
      "kind" => "channel",
      "source" => connection.connector,
      "connection" => connection.name,
      "connection_id" => connection.id,
      "channel" => channel["name"],
      "sender" => get_in(msg, ["sender", "id"]),
      "sender_name" => get_in(msg, ["sender", "name"]),
      "address" => address(msg)
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # The text, headed by where it came from, so the model knows which
  # connection and chat it is answering in.
  defp content(connection, msg) do
    "#{via(connection, msg)}\n#{style(connection)}#{speaker(msg)}#{msg["text"] || ""}"
  end

  # Where a chat message is the wrong shape for the service (an email, a
  # text), a second line says how the answer should read.
  defp style(connection) do
    case Norns.Connections.Catalog.style(connection) do
      nil -> ""
      style -> "[#{style}]\n"
    end
  end

  defp via(connection, msg) do
    service = (Norns.Connections.Catalog.get(connection.connector) || %{})["title"] || connection.connector
    "[#{service} via #{connection.name}, #{where(msg)}]"
  end

  # An email has a sender and a subject rather than a place.
  defp where(%{"subject" => subject} = msg) when is_binary(subject) do
    sender = msg["sender"] || %{}

    from =
      if sender["name"] in [nil, ""],
        do: sender["id"] || msg["chat"],
        else: "#{sender["name"]} <#{sender["id"]}>"

    "from #{one_line(from)}, subject: #{one_line(subject)}"
  end

  defp where(%{"dm" => true}), do: "in a DM"
  defp where(msg), do: "in #{msg["chat_name"] || msg["chat"]}"

  # The sender picks these, so they can't break out of the heading line.
  defp one_line(text), do: text |> String.replace(~r/[\s\[\]]+/u, " ") |> String.trim()

  defp speaker(%{"dm" => false, "sender" => %{"name" => name}})
       when is_binary(name) and name != "",
       do: "#{name}: "

  defp speaker(_msg), do: ""

  # What the reply needs to find its way back, and what a queued message
  # needs to be routed again.
  defp address(msg) do
    msg
    |> Map.take(["chat", "chat_name", "thread", "dm", "mentioned", "sender", "subject", "id"])
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp normalize(%{"chat" => chat} = raw) when is_binary(chat) or is_integer(chat) do
    msg =
      raw
      |> Map.take(["id", "chat", "chat_name", "thread", "dm", "mentioned", "sender", "subject", "text"])
      |> Map.update!("chat", &to_string/1)
      |> Map.update("id", nil, &(&1 && to_string(&1)))
      |> Map.update("thread", nil, &(&1 && to_string(&1)))
      |> Map.update("dm", false, &(&1 == true))
      |> Map.update("mentioned", false, &(&1 == true))
      |> Map.update("subject", nil, &if(is_binary(&1), do: &1, else: nil))
      |> Map.update("text", "", &if(is_binary(&1), do: &1, else: ""))
      |> Map.update("sender", nil, fn
        %{} = s ->
          s |> Map.take(["id", "name"]) |> Map.new(fn {k, v} -> {k, v && to_string(v)} end)

        _ ->
          nil
      end)

    {:ok, msg}
  end

  defp normalize(_raw), do: {:error, :missing_chat}
end
