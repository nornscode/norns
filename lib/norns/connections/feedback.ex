defmodule Norns.Connections.Feedback do
  @moduledoc """
  What people do to the agent's messages on a connection, recorded as
  outcomes (`Norns.Runs.Outcomes`) on the run that sent them.

  A gateway reports one piece of feedback with `connection_feedback`, in
  one shape whatever the service:

      %{"message" => "1700000000.000200",    # the service's id of the agent's message
        "kind" => "reaction",                # or "edit"
        "reaction" => "+1",                  # for a reaction: its name or emoji
        "text" => "...",                     # for an edit: the text it became
        "sender" => %{"id" => "U0456", "name" => "Anson"},
        "id" => "..."}                       # optional: the service's id for this feedback

  `message` is the id the gateway reported for the agent's message in
  `connection_sent` (`external_id`). Reactions that read as approval or
  disapproval become `positive` (score 1) or `negative` (score -1); any
  other reaction is recorded as `reaction` with its name as the text, and
  an edit as `edited` with the new text. A redelivery is not recorded
  twice.
  """

  import Ecto.Query

  alias Norns.Connections.{Connection, Message}
  alias Norns.Repo
  alias Norns.Runs
  alias Norns.Runs.Outcomes

  @positive ~w(+1 thumbsup thumbs_up white_check_mark heavy_check_mark ballot_box_with_check heart 100 tada raised_hands clap star 👍 ✅ ✔️ ❤️ 💯 🎉 🙌 👏 ⭐)
  @negative ~w(-1 thumbsdown thumbs_down x no_entry heavy_multiplication_x no_entry_sign 👎 ❌ ⛔ 🚫)

  @doc """
  Record one piece of feedback. `{:ok, outcome_event}`, or `{:error,
  reason}`: `:invalid` for a malformed report, `:not_found` when the
  message is not one this connection sent for a run.
  """
  def record(%Connection{} = connection, %{} = feedback) do
    with {:ok, attrs} <- outcome(feedback),
         {:ok, external_id} <- message_id(feedback),
         %Message{run_id: run_id} when not is_nil(run_id) <- sent_message(connection, external_id),
         %Runs.Run{} = run <- Runs.get_run(run_id) do
      by =
        %{"kind" => "connection", "connection" => connection.name, "connection_id" => connection.id, "message" => external_id}
        |> put_sender(feedback["sender"])

      Outcomes.record(run, Map.merge(attrs, %{"by" => by, "key" => key(connection, external_id, feedback)}))
      |> case do
        {:ok, event} -> {:ok, event}
        {:error, _} -> {:error, :invalid}
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_found}
    end
  end

  @doc false
  def outcome(%{"kind" => "reaction", "reaction" => reaction}) when is_binary(reaction) and reaction != "" do
    name = reaction |> String.trim(":") |> String.split("::") |> hd()

    cond do
      name in @positive -> {:ok, %{"label" => "positive", "score" => 1, "text" => reaction}}
      name in @negative -> {:ok, %{"label" => "negative", "score" => -1, "text" => reaction}}
      true -> {:ok, %{"label" => "reaction", "text" => reaction}}
    end
  end

  def outcome(%{"kind" => "edit", "text" => text}) when is_binary(text), do: {:ok, %{"label" => "edited", "text" => text}}
  def outcome(_), do: {:error, :invalid}

  defp message_id(%{"message" => id}) when is_binary(id) and id != "", do: {:ok, id}
  defp message_id(_), do: {:error, :invalid}

  defp sent_message(connection, external_id) do
    Repo.one(
      from m in Message,
        where: m.connection_id == ^connection.id and m.direction == "out" and m.external_id == ^external_id,
        limit: 1
    )
  end

  # One reaction per person per message; an edit per its own id when the
  # service gives one, else per text.
  defp key(connection, _external_id, %{"id" => id}) when is_binary(id) and id != "",
    do: "connection:#{connection.id}:#{id}"

  defp key(connection, external_id, feedback) do
    sender = get_in(feedback, ["sender", "id"]) || ""

    detail =
      case feedback["kind"] do
        "reaction" -> feedback["reaction"]
        _ -> :crypto.hash(:sha256, feedback["text"] || "") |> Base.encode16(case: :lower) |> binary_part(0, 16)
      end

    "connection:#{connection.id}:#{external_id}:#{sender}:#{feedback["kind"]}:#{detail}"
  end

  defp put_sender(by, %{} = sender), do: Map.put(by, "sender", Map.take(sender, ["id", "name"]))
  defp put_sender(by, _), do: by
end
