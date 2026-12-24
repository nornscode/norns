defmodule Norns.Conversations do
  @moduledoc "Conversation persistence and lookup."

  import Ecto.Query

  alias Norns.Conversations.Conversation
  alias Norns.Repo

  @doc """
  Every conversation of an account, newest first, each with its subagent and its
  latest run. This is the session list a client shows: one row per
  conversation across every subagent and gard.

  Conversations of archived subagents are left out — retiring a subagent is how
  you clear its sessions from the sidebar. They remain reachable by id.

  Archived sessions are left out too, unless `archived: true`, which lists
  only those: the drawer you go to when you want one back.

  Sub-subagent conversations are listed, because a client drawing a session tree
  needs them: a child parked on a question is what makes its parent session
  "needs you". They are recognisable by key (every child conversation key
  starts with `subagent`) and by the embedded run's `parent_run_id`.
  `subagents: false` leaves them out for a client that only wants top-level
  sessions. A conversation counts as a child's when every run in it has a
  `parent_run_id`; one a person has also messaged directly stays in, and so
  does one with no runs yet.
  """
  def list_sessions(account_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)
    archived? = Keyword.get(opts, :archived, false)
    subagents? = Keyword.get(opts, :subagents, true)

    conversations =
      from(c in Conversation, as: :conversation)
      |> join(:inner, [c], a in Norns.Subagents.Subagent, on: a.id == c.subagent_id)
      |> where([c, a], c.account_id == ^account_id and is_nil(a.archived_at))
      |> agent_filter(Keyword.get(opts, :agents, :all))
      |> archived_filter(archived?)
      |> subagent_filter(subagents?)
      |> order_by([c], desc: c.updated_at)
      |> limit(^limit)
      |> preload(:subagent)
      |> Repo.all()

    with_latest_runs(conversations)
  end

  defp archived_filter(query, true), do: where(query, [c], not is_nil(c.archived_at))
  defp archived_filter(query, _), do: where(query, [c], is_nil(c.archived_at))

  defp subagent_filter(query, true), do: query

  defp subagent_filter(query, _) do
    child_runs =
      from r in Norns.Runs.Run,
        where: r.conversation_id == parent_as(:conversation).id and not is_nil(r.parent_run_id),
        select: 1

    root_runs =
      from r in Norns.Runs.Run,
        where: r.conversation_id == parent_as(:conversation).id and is_nil(r.parent_run_id),
        select: 1

    where(query, [c], not exists(subquery(child_runs)) or exists(subquery(root_runs)))
  end

  @doc """
  Put a session away, or take it back out.

  Between closing a tab and deleting a conversation there was nothing.
  This is the middle: the session leaves the list and does not come back on
  restart, while its messages, runs, and events stay untouched — so it can
  be restored, and it is still readable by id in the meantime.

  Refuses while its latest run is in flight unless `force: true`. Archiving
  a session someone is waiting on is almost always a mistake.
  """
  def archive(account_id, id, opts \\ []), do: set_archived(account_id, id, DateTime.utc_now(), opts)

  @doc """
  Name a session, or clear the name it was given.

  A client titles a session from its first turn, which is a guess and
  sometimes a poor one. The name lives here so it is the same name in every
  window on every machine. Blank clears it and the guess comes back.
  """
  def rename(account_id, id, title) do
    title = if is_binary(title), do: String.trim(title), else: nil
    title = if title in [nil, ""], do: nil, else: String.slice(title, 0, 200)

    query = from c in Conversation, where: c.id == ^id and c.account_id == ^account_id

    case Repo.update_all(query, set: [title: title, updated_at: DateTime.utc_now()]) do
      {1, _} -> :ok
      {0, _} -> {:error, :not_found}
    end
  rescue
    Ecto.Query.CastError -> {:error, :not_found}
  end

  @doc "Take a session back out of the archive. See `archive/3`."
  def restore(account_id, id), do: set_archived(account_id, id, nil, force: true)

  defp set_archived(account_id, id, at, opts) do
    force = Keyword.get(opts, :force, false)

    with %Conversation{} = conversation <- Repo.get_by(Conversation, id: id, account_id: account_id),
         false <- not force and has_active_run?(id) do
      {1, _} = Repo.update_all(from(c in Conversation, where: c.id == ^id), set: [archived_at: at])

      # An archived session should not keep a process alive. Nothing is in
      # flight to lose: either no run is active, or the caller forced it.
      if at, do: Norns.Subagents.Registry.stop_subagent(account_id, conversation.subagent_id, conversation.key)

      :ok
    else
      nil -> {:error, :not_found}
      true -> {:error, :active_run}
    end
  rescue
    Ecto.Query.CastError -> {:error, :not_found}
  end

  defp has_active_run?(conversation_id) do
    Repo.exists?(
      from r in Norns.Runs.Run,
        where: r.conversation_id == ^conversation_id and r.status in ["pending", "running", "waiting"]
    )
  end

  @doc """
  Whether conversation `id` is the account's and its subagent is in the agent
  scope `agents`.
  """
  def in_scope?(account_id, id, agents) do
    query =
      from c in Conversation,
        join: a in Norns.Subagents.Subagent,
        on: a.id == c.subagent_id,
        where: c.id == ^id and c.account_id == ^account_id,
        select: a.agent_id

    case Repo.one(query) do
      nil -> false
      agent_id -> Norns.Agents.allowed?(agents, agent_id)
    end
  rescue
    Ecto.Query.CastError -> false
  end

  defp agent_filter(query, :all), do: query
  defp agent_filter(query, ids) when is_list(ids), do: where(query, [c, a], a.agent_id in ^ids)

  @doc "One conversation of an account with its subagent and latest run, or nil."
  def get_session(account_id, id) do
    case Repo.get_by(Conversation, id: id, account_id: account_id) do
      nil -> nil
      conversation -> conversation |> Repo.preload(:subagent) |> List.wrap() |> with_latest_runs() |> hd()
    end
  end

  @doc """
  How each run of a conversation ended: id and status, oldest first.

  The envelope of the history — no content — for clients rendering run
  boundaries in a transcript they did not watch being made.
  """
  def run_outcomes(conversation_id) do
    from(r in Norns.Runs.Run,
      where: r.conversation_id == ^conversation_id,
      order_by: [asc: r.inserted_at, asc: r.id],
      select: %{id: r.id, status: r.status}
    )
    |> Repo.all()
  end

  defp with_latest_runs([]), do: []

  defp with_latest_runs(conversations) do
    ids = Enum.map(conversations, & &1.id)

    latest =
      from(r in Norns.Runs.Run,
        where: r.conversation_id in ^ids,
        distinct: r.conversation_id,
        order_by: [asc: r.conversation_id, desc: r.inserted_at, desc: r.id]
      )
      |> Repo.all()
      |> Map.new(&{&1.conversation_id, &1})

    Enum.map(conversations, fn c -> %{conversation: c, run: Map.get(latest, c.id)} end)
  end

  def list_conversations(subagent_id) do
    Conversation
    |> where([c], c.subagent_id == ^subagent_id)
    |> order_by([c], desc: c.updated_at)
    |> Repo.all()
  end

  @doc """
  A conversation key no conversation has had, for a run that asked for a
  fresh one: `prefix` followed by a random UUID. Never a counter of this VM, which
  starts again after a restart and would name a conversation that already
  exists, so a "fresh" run could take up a parked run there or overwrite
  its history.
  """
  def fresh_key(prefix), do: prefix <> Ecto.UUID.generate()

  def get_conversation(id), do: Repo.get(Conversation, id)
  def get_conversation!(id), do: Repo.get!(Conversation, id)

  def get_conversation_by_subagent_key(subagent_id, key) do
    Conversation
    |> where([c], c.subagent_id == ^subagent_id and c.key == ^key)
    |> Repo.one()
  end

  def get_conversation_by_subagent_key!(subagent_id, key) do
    Conversation
    |> where([c], c.subagent_id == ^subagent_id and c.key == ^key)
    |> Repo.one!()
  end

  def create_conversation(attrs) do
    attrs = with_message_metrics(attrs)

    %Conversation{}
    |> Conversation.changeset(attrs)
    |> Repo.insert()
  end

  def update_conversation(%Conversation{} = conversation, attrs) do
    attrs = with_message_metrics(attrs)

    conversation
    |> Conversation.changeset(attrs)
    |> Repo.update()
  end

  def delete_conversation(%Conversation{} = conversation) do
    Repo.delete(conversation)
  end

  def find_or_create_conversation(subagent_id, account_id, key, attrs \\ %{}) do
    case get_conversation_by_subagent_key(subagent_id, key) do
      %Conversation{} = conversation ->
        {:ok, conversation}

      nil ->
        attrs =
          attrs
          |> Map.new()
          |> Map.put(:subagent_id, subagent_id)
          |> Map.put(:account_id, account_id)
          |> Map.put(:key, key)

        create_conversation(attrs)
    end
  end

  defp with_message_metrics(attrs) do
    attrs = Map.new(attrs)

    case Map.fetch(attrs, :messages) do
      {:ok, messages} when is_list(messages) ->
        attrs
        |> Map.put_new(:message_count, length(messages))
        |> Map.put_new(:token_estimate, estimate_tokens(messages))

      _ ->
        attrs
    end
  end

  @doc "A rough token count for `messages`: their encoded size over four."
  def estimate_tokens(messages) do
    messages
    |> Enum.map(&message_size/1)
    |> Enum.sum()
    |> Kernel.div(4)
  end

  defp message_size(%{content: content}), do: encoded_size(content)
  defp message_size(%{"content" => content}), do: encoded_size(content)
  defp message_size(_message), do: 0

  defp encoded_size(content) do
    content
    |> Jason.encode!()
    |> byte_size()
  end
end
