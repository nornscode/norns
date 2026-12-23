defmodule Norns.Subagents do
  @moduledoc "Subagent CRUD."

  import Ecto.Query

  alias Norns.Repo
  alias Norns.Subagents.Subagent

  @doc """
  Fetch a subagent by id, archived or not.

  Archived subagents stay readable: their runs are still in the log, and a run
  page has to be able to name the subagent that produced it.
  """
  def get_subagent!(id), do: Repo.get!(Subagent, id)

  @doc """
  Changeset check for anything that points at a subagent (hooks, triggers):
  the subagent must belong to the changeset's account. The foreign key alone
  only proves the subagent exists — in any account. Checked whenever either
  side changes, so an update cannot move the row into another account.
  """
  def validate_subagent_in_account(%Ecto.Changeset{} = changeset) do
    account_id = Ecto.Changeset.get_field(changeset, :account_id)
    subagent_id = Ecto.Changeset.get_field(changeset, :subagent_id)
    changed? = Enum.any?([:account_id, :subagent_id], &Map.has_key?(changeset.changes, &1))

    if not changed? or is_nil(subagent_id) or is_nil(account_id) or
         Repo.exists?(from a in Subagent, where: a.id == ^subagent_id and a.account_id == ^account_id) do
      changeset
    else
      Ecto.Changeset.add_error(changeset, :subagent_id, "does not exist")
    end
  end

  @doc """
  The account's live subagents, newest first. `agents` is an agent scope
  (`Norns.Agents`): `:all`, or the agent ids the caller may see.
  """
  def list_subagents(account_id, agents \\ :all) do
    Subagent
    |> where([a], a.account_id == ^account_id and is_nil(a.archived_at))
    |> Norns.Agents.scope_query(agents)
    |> order_by([a], desc: a.inserted_at)
    |> Repo.all()
  end

  @doc """
  A live subagent by name, within `agents`. Names are unique per account, so a
  name in an agent outside the scope reads as not found.
  """
  def get_subagent_by_name(account_id, name, agents \\ :all) do
    Subagent
    |> where([a], a.account_id == ^account_id and a.name == ^name and is_nil(a.archived_at))
    |> Norns.Agents.scope_query(agents)
    |> Repo.one()
  end

  @doc """
  Fetch a subagent of `account_id` that `agents` may see, archived or not.
  Anything else, another account's subagent included, is `{:error, :not_found}`.
  """
  def fetch_subagent(account_id, id, agents \\ :all) do
    with {:ok, id} <- cast_id(id),
         %Subagent{account_id: ^account_id} = subagent <- Repo.get(Subagent, id),
         true <- Norns.Agents.allowed?(agents, subagent.agent_id) do
      {:ok, subagent}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Whether `subagent_id` is a subagent of `account_id` in `agents`."
  def subagent_in_scope?(account_id, subagent_id, agents) do
    match?({:ok, _}, fetch_subagent(account_id, subagent_id, agents))
  end

  defp cast_id(id) when is_integer(id), do: {:ok, id}

  defp cast_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp cast_id(_), do: :error

  @doc """
  Archive a subagent: stamp `archived_at` and stop every process it has
  running. The row, its runs, and its conversations all stay — an event log
  you can delete is not a log. Archiving frees the name for reuse.

  Refuses while a run is in flight unless `force: true`, so cleaning up a
  stale subagent can never quietly kill work someone is waiting on. With
  `force: true` those runs are cancelled (`Norns.Runs.Cancel`), so none is
  left waiting forever on a subagent nobody can reach.
  """
  def archive(account_id, subagent_id, opts \\ []) do
    force = Keyword.get(opts, :force, false)

    if not force and has_active_run?(subagent_id) do
      {:error, :active_run}
    else
      query =
        from a in Subagent,
          where: a.id == ^subagent_id and a.account_id == ^account_id and is_nil(a.archived_at)

      case Repo.update_all(query, set: [archived_at: DateTime.utc_now()]) do
        {1, _} ->
          cancel_active_runs(subagent_id)
          Norns.Subagents.Registry.stop_all(account_id, subagent_id)
          :ok

        {0, _} ->
          {:error, :not_found}
      end
    end
  end

  @doc """
  Bring an archived subagent back. Refused with `{:error, :name_taken}`
  when a live subagent of the account now holds its name, and with
  `{:error, :agent_archived}` while its agent is archived.
  """
  def restore(account_id, subagent_id) do
    case fetch_subagent(account_id, subagent_id) do
      {:ok, %Subagent{archived_at: nil} = live} ->
        {:ok, live}

      {:ok, subagent} ->
        cond do
          agent_archived?(subagent.agent_id) -> {:error, :agent_archived}
          name_live?(account_id, subagent.name) -> {:error, :name_taken}
          true -> subagent |> Ecto.Changeset.change(archived_at: nil) |> Repo.update()
        end

      error ->
        error
    end
  end

  defp agent_archived?(agent_id) do
    Repo.exists?(from r in Norns.Agents.Agent, where: r.id == ^agent_id and not is_nil(r.archived_at))
  end

  defp name_live?(account_id, name) do
    Repo.exists?(from a in Subagent, where: a.account_id == ^account_id and a.name == ^name and is_nil(a.archived_at))
  end

  @doc "The archived subagents of an agent, latest first."
  def list_archived(account_id, agent_id) do
    Repo.all(
      from a in Subagent,
        where: a.account_id == ^account_id and a.agent_id == ^agent_id and not is_nil(a.archived_at),
        order_by: [desc: a.archived_at]
    )
  end

  defp cancel_active_runs(subagent_id) do
    from(r in Norns.Runs.Run, where: r.subagent_id == ^subagent_id and r.status in ["pending", "running", "waiting"])
    |> Repo.all()
    |> Enum.each(&Norns.Runs.Cancel.cancel/1)
  end

  defp has_active_run?(subagent_id) do
    Repo.exists?(
      from r in Norns.Runs.Run,
        where: r.subagent_id == ^subagent_id and r.status in ["pending", "running", "waiting"]
    )
  end

  @doc """
  Create a subagent. With no `agent_id`, it goes in the account's default
  agent.
  """
  def create_subagent(attrs) do
    %Subagent{}
    |> Subagent.changeset(put_default_agent(attrs))
    |> Repo.insert()
  end

  defp put_default_agent(attrs) do
    {account_key, agent_key} =
      if Enum.any?(Map.keys(attrs), &is_atom/1), do: {:account_id, :agent_id}, else: {"account_id", "agent_id"}

    case {Map.get(attrs, account_key), Map.get(attrs, agent_key)} do
      {account_id, nil} when not is_nil(account_id) ->
        Map.put(attrs, agent_key, Norns.Agents.default_agent!(account_id).id)

      _ ->
        attrs
    end
  end

  def update_subagent(%Subagent{} = subagent, attrs) do
    subagent
    |> Subagent.changeset(attrs)
    |> Repo.update()
  end
end
