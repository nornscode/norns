defmodule Norns.Subagents.Registry do
  @moduledoc "Manages subagent process lifecycle: start, stop, lookup, resume."

  alias Norns.Subagents.Process, as: SubagentProcess

  @doc "Start a new subagent process under the DynamicSupervisor."
  def start_subagent(subagent_id, account_id, opts \\ []) do
    conversation_key = Keyword.get(opts, :conversation_key, "default")

    child_opts =
      Keyword.merge(opts, subagent_id: subagent_id, account_id: account_id, conversation_key: conversation_key)

    DynamicSupervisor.start_child(Norns.SubagentSupervisor, {SubagentProcess, child_opts})
  end

  def start_conversation(subagent_id, account_id, conversation_key, opts \\ []) do
    start_subagent(subagent_id, account_id, Keyword.put(opts, :conversation_key, conversation_key))
  end

  @doc "Resume a subagent from an existing run's event log."
  def resume_subagent(run_id, subagent_id, account_id, opts \\ []) do
    conversation_key = Keyword.get(opts, :conversation_key, "default")

    child_opts =
      Keyword.merge(opts,
        subagent_id: subagent_id,
        account_id: account_id,
        resume_run_id: run_id,
        conversation_key: conversation_key
      )

    DynamicSupervisor.start_child(Norns.SubagentSupervisor, {SubagentProcess, child_opts})
  end

  @doc """
  Send a message to a running subagent. `{:error, :agent_paused}` while its
  Agent is paused (`Norns.Agents.Control`): nothing new starts then.
  `{:error, :not_found}` when `account_id` does not own the subagent.
  With `:group_id`, the run joins that run group (`Norns.Runs.Groups`);
  `{:error, :group_closed}` when the group takes no new runs.
  """
  def send_message(account_id, subagent_id, content, opts \\ []) do
    conversation_key = Keyword.get(opts, :conversation_key) || "run_#{System.unique_integer([:positive])}"

    with :ok <- owned(account_id, subagent_id),
         nil <- Norns.Agents.Control.paused_agent_of(subagent_id),
         :ok <- Norns.Runs.Groups.accepting(Keyword.get(opts, :group_id)),
         {:ok, pid} <- ensure_started(subagent_id, account_id, conversation_key, opts) do
      SubagentProcess.send_message(
        pid,
        content,
        Keyword.take(opts, [:context, :parent_run_id, :depth, :trigger_type, :gard_id, :interject, :origin, :input_policy, :group_id])
      )
    else
      %Norns.Agents.Agent{} -> {:error, :agent_paused}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send `content` into the conversation `run` ran in, as a child's notice
  (`Norns.Subagents.ChildNotice`): it starts a run there if the conversation
  is idle, or joins the one under way. `{:error, :busy}` while it is parked.
  """
  def deliver_notice(run, content, origin) do
    with {:ok, key} <- conversation_key_for(run) do
      send_message(run.account_id, run.subagent_id, content, conversation_key: key, trigger_type: "child", origin: origin)
    end
  end

  @doc """
  Deliver a human's answer to the subagent parked on a run's `ask_human` call.

  The run's conversation persists the key the process registered under, so the
  exact parked process is recoverable even for runs started without an explicit
  conversation key.

  The answer is for `run` only: when the conversation has moved on to another
  run, it is refused with `{:error, :not_waiting}`. `:question_id` (or, while
  it names one question, `:tool_call_id`) says which question; without one
  it is taken only while the run has asked one question. Otherwise
  `{:error, {:stale_question, open}}` or `{:error, {:question_required,
  open}}`, where `open` is the question still open; a malformed id is
  `{:error, {:invalid_question_id, key}}`. A `nil` value is left out. A
  refusal logs nothing. The rules are `SubagentProcess.reply_to_human/3`'s.

  Returns `:ok`, as it always has; `answer_question/4` is the same call and
  returns `{:ok, answered}`, the question it answered, shaped like `open`.
  """
  def reply_to_human(account_id, run, answer, opts \\ []) do
    case answer_question(account_id, run, answer, opts) do
      {:ok, _tool_call_id} -> :ok
      error -> error
    end
  end

  @doc "`reply_to_human/4`, returning `{:ok, answered}` for the question it answered."
  def answer_question(account_id, run, answer, opts \\ []) do
    expect =
      opts
      |> Keyword.take([:tool_call_id, :question_id])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
      |> Map.put(:run_id, run.id)

    with true <- run.account_id == account_id || {:error, :not_found},
         {:ok, key} <- conversation_key_for(run),
         {:ok, pid} <- lookup(account_id, run.subagent_id, key) do
      SubagentProcess.reply_to_human(pid, answer, expect)
    else
      :error -> {:error, :not_running}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Tell the run parked on a personal sign-in that the person finished it (`Norns.OAuth`)."
  def credential_connected(account_id, run, provider, answer) do
    with {:ok, key} <- conversation_key_for(run),
         {:ok, pid} <- lookup(account_id, run.subagent_id, key) do
      SubagentProcess.credential_connected(pid, run.id, provider, answer)
    else
      :error -> {:error, :not_running}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Cancel a run through the process that holds it (`Norns.Runs.Cancel` is the
  caller; it handles a run with no process). `{:error, :not_running}` when
  no process is registered for the run's conversation.
  """
  def cancel_run(account_id, run) do
    with {:ok, key} <- conversation_key_for(run),
         {:ok, pid} <- lookup(account_id, run.subagent_id, key) do
      SubagentProcess.cancel(pid, run.id)
    else
      :error -> {:error, :not_running}
      {:error, reason} -> {:error, reason}
    end
  end

  defp conversation_key_for(%{conversation_id: nil}), do: {:ok, "default"}

  defp conversation_key_for(%{conversation_id: id}) do
    case Norns.Conversations.get_conversation(id) do
      nil -> {:error, :not_found}
      conversation -> {:ok, conversation.key}
    end
  end

  @doc "Stop a running subagent process gracefully."
  def stop_subagent(account_id, subagent_id, conversation_key \\ "default") do
    case lookup(account_id, subagent_id, conversation_key) do
      {:ok, pid} ->
        DynamicSupervisor.terminate_child(Norns.SubagentSupervisor, pid)

      :error ->
        {:error, :not_found}
    end
  end

  @doc """
  Stop every running process of a subagent, whatever conversation it is on.
  Returns how many were stopped. Used when archiving: the definition is
  going away, so none of its conversations should keep running.
  """
  def stop_all(account_id, subagent_id) do
    Norns.SubagentRegistry
    |> Registry.select([
      {{{:"$1", :"$2", :"$3"}, :"$4", :_}, [{:==, :"$1", account_id}, {:==, :"$2", subagent_id}], [:"$4"]}
    ])
    |> Enum.count(fn pid ->
      DynamicSupervisor.terminate_child(Norns.SubagentSupervisor, pid) == :ok
    end)
  end

  @doc "Look up a running subagent process."
  def lookup(account_id, subagent_id, conversation_key \\ "default") do
    case Registry.lookup(Norns.SubagentRegistry, {account_id, subagent_id, conversation_key}) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end

  @doc "Check if a subagent process is alive."
  def alive?(account_id, subagent_id, conversation_key \\ "default") do
    case lookup(account_id, subagent_id, conversation_key) do
      {:ok, pid} -> Process.alive?(pid)
      :error -> false
    end
  end

  defp ensure_started(subagent_id, account_id, conversation_key, opts) do
    case lookup(account_id, subagent_id, conversation_key) do
      {:ok, pid} ->
        {:ok, pid}

      :error ->
        case start_subagent(subagent_id, account_id, Keyword.put(opts, :conversation_key, conversation_key)) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # A process refuses to start for an account that does not own its subagent
  # (`SubagentProcess.init/1`); this asks first, so a message is not held
  # for a paused Agent of another account either.
  defp owned(account_id, subagent_id) do
    import Ecto.Query, only: [from: 2]

    if Norns.Repo.exists?(from s in Norns.Subagents.Subagent, where: s.id == ^subagent_id and s.account_id == ^account_id),
      do: :ok,
      else: {:error, :not_found}
  end
end
