defmodule Norns.Connections.Outbound do
  @moduledoc """
  Outbound: what a run that came in through a connection says back.

  The subagent process calls `notify/4` on each broadcast, beside run
  webhooks. For a run whose origin is a channel, or a subagent's own
  follow-up of one (`Norns.Schedules`, which copies the address over), or a
  run of a trigger with `post_to` (`Norns.Triggers.post_to/3`):

    * `:waiting_for_user` — the `ask_human` question goes to the address the
      run came from; the person's next message there answers it.
    * `:completed` — the run's output goes there.
    * `:error` — a short apology goes there, unless the run was cancelled.
    * `:superseded` — nothing: a newer message took over (input policy
      `steer` or `interrupt`), and whatever the run would have said is
      stale. The run that took over answers instead.

  Each is stored as an outbound `Message` and pushed to the gateway that
  holds the connection (`connection_deliver`). With no gateway connected it
  stays `pending` and is sent when one claims the connection
  (`flush_pending/1`). After a run ends, the next message queued on its
  conversation is routed (`Norns.Connections.Router.flush/2`).
  """

  require Logger

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Connections
  alias Norns.Connections.{Connection, Gateways, Message, Router}

  @failed_text "Sorry, something went wrong and I couldn't finish that."
  @pending_window_hours 24

  def notify(_account_id, nil, _event, _payload), do: :ok

  def notify(
        account_id,
        %{origin: %{"kind" => kind, "connection_id" => connection_id} = origin} = run,
        event,
        payload
      )
      when kind in ["channel", "schedule", "event"] do
    case Repo.get_by(Connection, id: connection_id, account_id: account_id) do
      %Connection{} = connection -> handle(connection, origin, run, event, payload)
      nil -> :ok
    end
  rescue
    error ->
      Logger.error("Connection outbound failed for run #{run.id}: #{Exception.message(error)}")
      :ok
  end

  def notify(_account_id, _run, _event, _payload), do: :ok

  defp handle(connection, origin, run, :waiting_for_user, payload) do
    send_text(connection, origin, run, "question", payload[:question])
  end

  defp handle(connection, origin, run, :completed, payload) do
    send_text(connection, origin, run, "reply", text(payload[:output]))
    after_run(connection, run)
  end

  defp handle(connection, origin, run, :error, _payload) do
    unless get_in(Map.get(run, :failure_metadata) || %{}, ["error_code"]) == "cancelled" do
      send_text(connection, origin, run, "failed", @failed_text)
    end

    after_run(connection, run)
  end

  # Under interrupt nothing took over, so the conversation is free for what
  # is queued on it.
  defp handle(connection, _origin, run, :superseded, payload) do
    if is_nil(payload[:superseded_by_run_id]), do: after_run(connection, run), else: :ok
  end

  defp handle(_connection, _origin, _run, _event, _payload), do: :ok

  defp after_run(connection, run) do
    case conversation_key(run) do
      nil -> :ok
      key -> Router.flush(connection.id, key)
    end
  end

  defp conversation_key(%{conversation_id: nil}), do: nil

  defp conversation_key(%{conversation_id: id}) do
    case Norns.Conversations.get_conversation(id) do
      nil -> nil
      conversation -> conversation.key
    end
  end

  defp send_text(_connection, _origin, _run, _kind, text) when text in [nil, ""], do: :ok

  defp send_text(connection, origin, run, kind, text) do
    {:ok, message} =
      Connections.record_message(%{
        account_id: connection.account_id,
        connection_id: connection.id,
        direction: "out",
        status: "pending",
        address: Map.get(origin, "address", %{}),
        text: text,
        detail: kind,
        channel: origin["channel"],
        agent_id: Map.get(run, :agent_id),
        subagent_id: run.subagent_id,
        run_id: run.id
      })

    deliver(connection, message)
  end

  @doc "Push an outbound message to the connection's gateway, if one holds it."
  def deliver(%Connection{} = connection, %Message{} = message) do
    case Gateways.owner(connection.id) do
      {:ok, pid} -> send(pid, {:connection_deliver, payload(message)})
      :error -> :ok
    end

    :ok
  end

  @doc "The push a gateway receives for one outbound message."
  def payload(%Message{} = message) do
    %{
      message_id: message.id,
      connection_id: message.connection_id,
      kind: message.detail,
      address: message.address,
      text: message.text,
      run_id: message.run_id
    }
  end

  @doc """
  Outbound messages still pending from the last day, oldest first: what a
  gateway that just claimed the connection is sent.
  """
  def pending(connection_id) do
    since = DateTime.add(DateTime.utc_now(), -@pending_window_hours, :hour)

    Repo.all(
      from(m in Message,
        where:
          m.connection_id == ^connection_id and m.direction == "out" and m.status == "pending" and
            m.inserted_at >= ^since,
        order_by: [asc: m.id]
      )
    )
  end

  @doc """
  The gateway's report on one outbound message. `external_id` is the
  service's id for the message it posted, which feedback on it
  (`Norns.Connections.Feedback`) names.
  """
  def delivered(connection_id, message_id, ok?, detail \\ nil, external_id \\ nil) do
    case Connections.get_message(connection_id, message_id) do
      %Message{direction: "out"} = message ->
        Connections.update_message(message, %{
          status: if(ok?, do: "sent", else: "failed"),
          detail: if(ok?, do: message.detail, else: detail || "failed"),
          external_id: if(is_binary(external_id) and external_id != "", do: external_id, else: message.external_id)
        })

      _ ->
        {:error, :not_found}
    end
  end

  # Output is whatever the worker returned: a string, or content blocks.
  defp text(output) when is_binary(output), do: output

  defp text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => t} -> [t]
      %{type: "text", text: t} -> [t]
      t when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("\n\n")
  end

  defp text(%{"text" => t}) when is_binary(t), do: t
  defp text(nil), do: nil
  defp text(other), do: Jason.encode!(other)
end
