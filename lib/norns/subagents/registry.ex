defmodule Norns.Subagents.Registry do
  @moduledoc "Manages subagent process lifecycle: start, stop, lookup, resume."

  require Logger

  alias Norns.Subagents.Process, as: SubagentProcess

  @doc "Start a new subagent process under the DynamicSupervisor."
  def start_subagent(subagent_id, account_id, opts \\ []) do
    conversation_key = Keyword.get(opts, :conversation_key, "default")

    child_opts =
      Keyword.merge(opts, subagent_id: subagent_id, account_id: account_id, conversation_key: conversation_key)

    start_watched(child_opts, {account_id, subagent_id, conversation_key})
  end

  # Every process the supervisor starts is watched (`Norns.Subagents.Recovery`):
  # if it dies with its run, the run comes back.
  defp start_watched(child_opts, key) do
    with {:ok, pid} <- DynamicSupervisor.start_child(Norns.SubagentSupervisor, {SubagentProcess, child_opts}) do
      Norns.Subagents.Recovery.watch(pid, key)
      {:ok, pid}
    end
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

    # Every way of resuming a run by id comes through here, so the gate is
    # here: boot, the sweep, the watcher, a parent bringing back its child,
    # a fork, a cancel settling an ended log. Ownership comes first, so the
    # gate says nothing about another account's run.
    with {:ok, run} <- run_owned_by(run_id, subagent_id, account_id),
         :ok <- Norns.Subagents.Recovery.gate(run) do
      start_watched(child_opts, {account_id, subagent_id, conversation_key})
    end
  end

  # The answers `SubagentProcess.start_link/1` gives, in its order: a
  # subagent of another account is `:not_found`, a run that is not the
  # subagent's (in its account and Agent) `:run_not_found`.
  defp run_owned_by(run_id, subagent_id, account_id) do
    with :ok <- owned(account_id, subagent_id) do
      case Norns.Repo.get(Norns.Runs.Run, run_id) do
        %Norns.Runs.Run{subagent_id: ^subagent_id, account_id: ^account_id} = run -> {:ok, run}
        _ -> {:error, :run_not_found}
      end
    end
  end

  @doc """
  Send a message to a running subagent. `{:error, :agent_paused}` while its
  Agent is paused (`Norns.Agents.Control`): nothing new starts then.
  `{:error, :not_found}` when `account_id` does not own the subagent.
  With `:group_id`, the run joins that run group (`Norns.Runs.Groups`);
  `{:error, :group_closed}` when the group takes no new runs.
  """
  def send_message(account_id, subagent_id, content, opts \\ []) do
    conversation_key = Keyword.get(opts, :conversation_key) || Norns.Conversations.fresh_key("run_")

    with :ok <- owned(account_id, subagent_id),
         nil <- Norns.Agents.Control.paused_agent_of(subagent_id),
         :ok <- Norns.Runs.Groups.accepting(Keyword.get(opts, :group_id)) do
      deliver(subagent_id, account_id, conversation_key, content, opts, 3)
    else
      %Norns.Agents.Agent{} -> {:error, :agent_paused}
      {:error, reason} -> {:error, reason}
    end
  end

  # A process stops on its own only when idle, with reason `:normal`, and
  # it stops only between messages: a call that meets that exit (or a pid
  # already gone) was never served, so sending again to a new process
  # cannot do the work twice. Bounded, because the registry drops a dead
  # pid's name a moment after the exit.
  defp deliver(subagent_id, account_id, conversation_key, content, opts, attempts) do
    call_opts = Keyword.take(opts, [:context, :parent_run_id, :depth, :trigger_type, :gard_id, :interject, :origin, :input_policy, :group_id])

    with {:ok, pid} <- ensure_started(subagent_id, account_id, conversation_key, opts) do
      try do
        SubagentProcess.send_message(pid, content, call_opts)
      catch
        :exit, {reason, _} when reason in [:normal, :noproc] and attempts > 1 ->
          Process.sleep(5)
          deliver(subagent_id, account_id, conversation_key, content, opts, attempts - 1)

        # The process was gone before the call reached it: the message was
        # never taken, so it is a plain refusal.
        :exit, {:noproc, _call} ->
          {:error, :busy}

        # The process died while the call was with it. It may have taken
        # the message (started the run, logged the answer) before it died,
        # and recovery then carries that on, so this is not a refusal: a
        # caller that retried would say it twice. A timeout exits, as it
        # always has: the message may yet be taken.
        :exit, {reason, _call} when reason != :timeout ->
          Logger.warning("Message to #{inspect({subagent_id, conversation_key})}: its process died before answering (#{inspect(reason)})")
          {:error, :indeterminate}
      end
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
    with {:ok, pid} <- holder_or_conversation(account_id, run) do
      SubagentProcess.cancel(pid, run.id)
    else
      :error -> {:error, :not_running}
      {:error, reason} -> {:error, reason}
    end
  end

  defp holder_or_conversation(account_id, run) do
    case run_holder(run.id) do
      {:ok, pid} ->
        {:ok, pid}

      :error ->
        with {:ok, key} <- conversation_key_for(run), do: lookup(account_id, run.subagent_id, key)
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

  @doc """
  Claim `run_id` for the calling process: the registry's record that this
  process holds the run, dropped when it dies. A process holds at most one
  claim, so claiming a run releases the one before. `{:error, {:held, pid}}`
  when another live process holds it.

  A process claims a run before it acts on it, and claims it before it looks
  at the run's log under the run's lock (`Process`). An orphan end checks
  the claim under that same lock (`Norns.Runs.Cancel.end_orphan/3`), so the
  two cannot both go ahead: either the end commits first and the process
  finds it, or the claim is there and the end is refused.
  """
  def claim_run(run_id) do
    me = self()

    case Registry.register(Norns.SubagentRegistry, {:run, run_id}, nil) do
      {:ok, _} ->
        for {:run, other} <- Registry.keys(Norns.SubagentRegistry, me), other != run_id do
          Registry.unregister(Norns.SubagentRegistry, {:run, other})
        end

        :ok

      {:error, {:already_registered, ^me}} ->
        :ok

      {:error, {:already_registered, pid}} ->
        {:error, {:held, pid}}
    end
  end

  @doc "The live process that holds `run_id` (`claim_run/1`), if any."
  def run_holder(run_id) do
    case Registry.lookup(Norns.SubagentRegistry, {:run, run_id}) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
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
