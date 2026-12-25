defmodule Norns.Runs.Fork do
  @moduledoc """
  Fork a run from a step.

  The new run starts from the parent's history as it stood after `step`:
  the messages replayed from the log up to that step (the way resume
  replays them) and the compaction summary, if any, written as the first
  checkpoint of the new run. If the step ended with tool calls still
  unanswered, the fork drops that assistant turn so the model decides
  again. An optional `message` is appended as a user turn.

  A fork is a task-mode run in a fresh conversation, never appended to
  the parent's, and stays on the parent's gard, where the working tree
  is. `system_prompt` and `model` overrides create a variant subagent (the
  def with the overrides applied) and fork onto it: the process re-reads
  its def every step, so an override has nowhere else to live, and one
  subagent per variant keeps prompt experiments legible.

  Core copies content here and never reads it.
  """

  alias Norns.{Subagents, Conversations, Runs}
  alias Norns.Subagents.Registry
  alias Norns.Subagents.Replay
  alias Norns.Runs.Run
  alias Norns.Runtime.{Content, Events}

  @type opts :: [step: non_neg_integer(), message: term(), system_prompt: String.t() | nil, model: String.t() | nil]

  @spec fork(Run.t(), opts()) ::
          {:ok, %{run: Run.t(), subagent: Subagents.Subagent.t()}} | {:error, :not_found | {:invalid, String.t()} | term()}
  def fork(%Run{} = parent, opts) do
    with {:ok, base} <- parent_subagent(parent),
         {:ok, step} <- parse_step(Keyword.get(opts, :step), parent),
         {:ok, message} <- parse_message(Keyword.get(opts, :message)),
         # Nothing new starts for a paused Agent or an archived subagent.
         :ok <- allowed(Norns.Subagents.Recovery.allowed(%{subagent_id: parent.subagent_id})),
         {:ok, subagent} <- subagent_for(base, opts) do
      history = Replay.history_at(parent, step)
      messages = history.messages |> drop_unanswered(history.pending_tools?) |> append_message(message)

      key = Conversations.fresh_key("fork_#{parent.id}_")

      input =
        %{"user_message" => message || "", "fork" => fork_input(parent, step, opts)}

      checkpoint =
        %{"messages" => messages, "step" => 0}
        |> then(fn c -> if history.summary, do: Map.put(c, "summary", history.summary), else: c end)

      # Published whole or not at all: a sweep that sees the run sees it with
      # its opening checkpoint, never as a bare row it would replay from the
      # conversation alone. A new conversation, never one found by key.
      with {:ok, run} <- publish(parent, subagent, key, messages, history, input, checkpoint) do
        if after_publish = Keyword.get(opts, :after_publish), do: after_publish.(run)

        # A sweep may already have started the process on the fork's
        # conversation: then that process holds the run, which is the fork
        # running.
        case Registry.resume_subagent(run.id, subagent.id, parent.account_id, conversation_key: key) do
          {:ok, _pid} -> {:ok, %{run: Runs.get_run!(run.id), subagent: subagent}}
          {:error, {:already_started, _pid}} -> {:ok, %{run: Runs.get_run!(run.id), subagent: subagent}}
          {:error, reason} -> {:error, reason}
        end
      end
    end
  end

  defp allowed(:ok), do: :ok
  defp allowed(reason), do: {:error, reason}

  defp publish(parent, subagent, key, messages, history, input, checkpoint) do
    Norns.Repo.transaction(fn ->
      {:ok, conversation} =
        Conversations.create_conversation(%{
          subagent_id: subagent.id,
          account_id: parent.account_id,
          key: key,
          messages: messages,
          summary: Content.to_column(history.summary)
        })

      {:ok, run} =
        Runs.create_run(%{
          subagent_id: subagent.id,
          account_id: parent.account_id,
          conversation_id: conversation.id,
          trigger_type: "fork",
          origin: %{"kind" => "fork", "run_id" => parent.id},
          caller: Norns.Runs.Caller.from_origin(%{"kind" => "fork"}, parent),
          origin_run_id: parent.id,
          input: input,
          status: "running",
          gard_id: parent.gard_id
        })

      {:ok, _} = Runs.append_event(run, unwrap!(Events.run_started()))
      {:ok, _} = Runs.append_event(run, unwrap!(Events.checkpoint_saved(checkpoint)))
      run
    end)
  end

  defp parse_step(step, parent) when is_binary(step) do
    case Integer.parse(step) do
      {n, ""} -> parse_step(n, parent)
      _ -> {:error, {:invalid, "step must be a non-negative integer"}}
    end
  end

  defp parse_step(step, parent) when is_integer(step) and step >= 0 do
    last = last_step(parent)

    if step <= last do
      {:ok, step}
    else
      {:error, {:invalid, "step #{step} is beyond the run's last step (#{last})"}}
    end
  end

  defp parse_step(_step, _parent), do: {:error, {:invalid, "step must be a non-negative integer"}}

  defp last_step(parent) do
    parent.id
    |> Runs.list_events()
    |> Enum.map(& &1.payload["step"])
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> 0 end)
  end

  defp parse_message(nil), do: {:ok, nil}
  defp parse_message(""), do: {:ok, nil}

  defp parse_message(message) do
    if Content.valid?(message), do: {:ok, message}, else: {:error, {:invalid, "message must be text or a content block"}}
  end

  # An assistant turn whose tool calls never got results would leave the
  # model waiting on answers that will never come; drop it and let it choose.
  defp drop_unanswered(messages, false), do: messages

  defp drop_unanswered(messages, true) do
    case Enum.find_index(Enum.reverse(messages), &assistant_with_tool_calls?/1) do
      nil -> messages
      from_end -> Enum.take(messages, length(messages) - from_end - 1)
    end
  end

  defp assistant_with_tool_calls?(%{role: "assistant", tool_calls: calls}) when is_list(calls) and calls != [], do: true
  defp assistant_with_tool_calls?(%{"role" => "assistant", "tool_calls" => calls}) when is_list(calls) and calls != [], do: true
  defp assistant_with_tool_calls?(_), do: false

  defp append_message(messages, nil), do: messages
  defp append_message(messages, message), do: messages ++ [%{role: "user", content: message}]

  # The parent's subagent, if it is in the parent's account and Agent. A
  # row that disagrees (older data) forks nothing: no variant, conversation
  # or run is written for it, and it reads as not found.
  defp parent_subagent(%Run{account_id: account_id, agent_id: agent_id, subagent_id: subagent_id}) do
    case Norns.Repo.get(Subagents.Subagent, subagent_id) do
      %Subagents.Subagent{account_id: ^account_id, agent_id: ^agent_id} = subagent -> {:ok, subagent}
      _ -> {:error, :not_found}
    end
  end

  defp subagent_for(base, opts) do
    overrides = Enum.reject([system_prompt: opts[:system_prompt], model: opts[:model]], fn {_k, v} -> v in [nil, ""] end)

    if overrides == [] do
      {:ok, base}
    else
      Subagents.create_subagent(%{
        account_id: base.account_id,
        agent_id: base.agent_id,
        name: "#{base.name}-fork-#{System.unique_integer([:positive])}",
        purpose: base.purpose,
        status: "idle",
        system_prompt: Keyword.get(overrides, :system_prompt, base.system_prompt),
        model: Keyword.get(overrides, :model, base.model),
        model_config: base.model_config,
        tools_config: base.tools_config,
        max_steps: base.max_steps
      })
    end
  end

  defp fork_input(parent, step, opts) do
    %{"run_id" => parent.id, "step" => step}
    |> then(fn m -> if opts[:system_prompt] in [nil, ""], do: m, else: Map.put(m, "system_prompt", opts[:system_prompt]) end)
    |> then(fn m -> if opts[:model] in [nil, ""], do: m, else: Map.put(m, "model", opts[:model]) end)
  end

  defp unwrap!({:ok, event}), do: event
  defp unwrap!({:error, reason}), do: raise(ArgumentError, "invalid event: #{inspect(reason)}")
end
