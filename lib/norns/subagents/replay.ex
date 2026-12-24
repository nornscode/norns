defmodule Norns.Subagents.Replay do
  @moduledoc """
  A subagent's state, rebuilt from the run's event log.

  This is the half of durability you only see when something goes wrong: a
  process dies, the node restarts, a fork needs the history as it stood
  fifteen steps ago. In every case the answer comes from the same fold —
  start from the run's opening history (what its first `llm_request`
  carried), apply the events in order, and end with the messages, the step,
  the compaction summary, and whatever tool calls were left unanswered.

  A `checkpoint_saved` is a marker in that fold, not a snapshot: it carries
  the step, the count, and the summary, and the history at that point is
  what the fold has built. A checkpoint that does carry `messages` — a
  fork's opening one, or one written before checkpoints became markers — is
  honoured as the latest point the fold can start from instead.

  It reads the envelope only. A message's content is carried through the
  fold untouched, which is why a replay works the same on a log full of
  ciphertext (`test/norns/runtime/opaque_content_test.exs`).

  Unanswered tool calls are the reason `rebuild_state/2` returns a
  `resume_action`: the process resumes by re-dispatching exactly those.
  """

  alias Norns.Subagents.Messages
  alias Norns.Runs
  alias Norns.Runtime.Content

  # Fields only replay puts on a pending tool call, each read from an event
  # core wrote itself: the dispatch a `tool_call` recorded (key, gard, pack),
  # the child a `subagent_launched` started, when a `waiting_for_timer` wait
  # began. Dispatch acts on them (reattach, route, key), so a call as a model
  # or worker sent it must never carry them: `from_model/1` drops them.
  @replay_fields ~w(idempotency_key dispatch_gard dispatch_pack child_run_id ask deadline_at wait_started_at)

  @doc """
  A tool call as the model's response carried it, without the fields only
  replay may set. Dispatch takes a model's calls through this; replay builds
  its pending calls from it, then adds what core's own events recorded.
  """
  def from_model(%{} = tool_call), do: Map.drop(tool_call, @replay_fields)
  def from_model(tool_call), do: tool_call

  @doc "Rebuild subagent state from the event log for a given run."
  def rebuild_state(run_id, base_state) do
    run = Runs.get_run!(run_id)
    events = Runs.list_events(run_id)

    if events == [] do
      {:error, :no_events}
    else
      base_state = restore_conversation_for_run(base_state, run)
      {initial_messages, initial_summary} = opening_history(events, base_state, run)

      {messages, step, resume_action, summary, said} =
        replay_from_events(initial_messages, initial_summary, events)

      {input_tokens, output_tokens} = sum_token_usage(events)

      {:ok,
       base_state
       |> Map.put(:run, run)
       |> Map.put(:messages, messages)
       |> Map.put(:summary, summary)
       |> Map.put(:step, step)
       |> Map.put(:status, :running)
       |> Map.put(:resume_action, resume_action)
       |> Map.put(:interjections, said)
       |> Map.put(:input_tokens, input_tokens)
       |> Map.put(:output_tokens, output_tokens)
       # The gard rides on the run row — a resumed run must keep its
       # affinity or replayed tool dispatch would leak to no-gard workers.
       |> Map.put(:gard_id, run.gard_id)}
    end
  end

  @doc """
  The history of a run as it stood after `max_step`: the messages, the
  compaction summary, and whether that step left tool calls unanswered.
  Replays the log the way resume does, stopping at the step, from the
  history the run's first LLM request carried. Used by fork.
  """
  def history_at(run, max_step) do
    all_events = Runs.list_events(run.id)

    events =
      Enum.filter(all_events, fn event ->
        case event.payload["step"] do
          step when is_integer(step) -> step <= max_step
          _ -> true
        end
      end)

    {initial_messages, initial_summary} =
      opening_history(all_events, %{conversation: nil, messages: [], summary: nil}, run)

    {messages, _step, resume_action, summary, _said} =
      replay_from_events(initial_messages, initial_summary, events)

    %{
      messages: messages,
      summary: summary,
      pending_tools?: match?({:resume_tools, _}, resume_action)
    }
  end

  # What the run started from is what its first LLM request carried. The
  # conversation row cannot stand in for it: the row moves on after the run,
  # and during one it moves on at compaction, so a resume that started from
  # the row would drop the folded prefix twice. The row is the fallback only
  # for a run that died before its first request was logged.
  defp opening_history(events, base_state, run) do
    case Enum.find(events, &(&1.event_type == "llm_request")) do
      %{payload: %{"messages" => msgs} = payload} when is_list(msgs) ->
        {Messages.normalize(msgs), payload["summary"]}

      _ ->
        base = restore_conversation_for_run(base_state, run)
        {initial_messages_for_replay(base, run), base.summary}
    end
  end

  defp restore_conversation_for_run(state, run) do
    conversation = run.conversation || state.conversation
    messages = if conversation, do: Messages.normalize(conversation.messages), else: []
    summary = if conversation, do: conversation.summary, else: nil

    state
    |> Map.put(:conversation, conversation)
    |> Map.put(:messages, messages)
    |> Map.put(:summary, summary)
  end

  defp initial_messages_for_replay(state, run) do
    messages = state.messages
    context = get_in(run.input, ["context"])
    user_message = get_in(run.input, ["user_message"])

    context_messages = Messages.from_context(context)

    messages = messages ++ context_messages

    if Content.valid?(user_message) do
      messages ++ [%{role: "user", content: user_message}]
    else
      messages
    end
  end

  defp replay_from_events(initial_messages, initial_summary, events) do
    snapshot = events |> Enum.reverse() |> Enum.find(&snapshot?/1)

    case snapshot do
      %{payload: %{"messages" => messages, "step" => step} = payload} ->
        post_snapshot =
          Enum.drop_while(events, fn event -> event.sequence <= snapshot.sequence end)

        replay_events_onto(
          Messages.normalize(messages),
          step,
          [],
          payload["summary"] || initial_summary,
          post_snapshot,
          true
        )

      nil ->
        replay_events_onto(initial_messages, 0, [], initial_summary, events, false)
    end
  end

  # A checkpoint that carries the history: a fork's opening one, or one
  # written before checkpoints became markers.
  defp snapshot?(%{event_type: type, payload: %{"messages" => messages}})
       when type in ["checkpoint_saved", "checkpoint"] and is_list(messages),
       do: true

  defp snapshot?(_event), do: false

  # `said` is what a person said into the run (`user_message`) that has not
  # reached the history yet. The process folds it in just before an LLM
  # call, so the fold here is at the `llm_request` that call logged — except
  # the run's first, whose history (the fold's starting point) already
  # carries anything said before it. Left over at the end, it is still
  # waiting, and the resumed process holds it again.
  defp replay_events_onto(messages, step, pending_tool_calls, summary, events, opened?) do
    {msgs, current_step, pending_calls, summary, said, _opened?} =
      Enum.reduce(events, {messages, step, pending_tool_calls, summary, [], opened?}, fn event,
                                                                                         acc ->
        replay_event(event, acc)
      end)

    resume_action =
      if pending_calls != [], do: {:resume_tools, pending_calls}, else: :llm_loop

    {msgs, current_step, resume_action, summary, said}
  end

  defp replay_event(
         %{event_type: "user_message"} = event,
         {msgs, step, calls, summary, said, opened?}
       ),
       do: {msgs, step, calls, summary, said ++ [event.payload["content"]], opened?}

  defp replay_event(%{event_type: "llm_request"}, {msgs, step, calls, summary, said, true}),
    do: {msgs ++ Enum.map(said, &%{role: "user", content: &1}), step, calls, summary, [], true}

  defp replay_event(%{event_type: "llm_request"}, {msgs, step, calls, summary, _said, false}),
    do: {msgs, step, calls, summary, [], true}

  defp replay_event(event, {msgs, step, calls, summary, said, opened?}) do
    {msgs, step, calls, summary} = replay_step(event, {msgs, step, calls, summary})
    {msgs, step, calls, summary, said, opened?}
  end

  # The answer to a call given up on (superseded, cancelled, timed out):
  # logged for its usage, never part of the history.
  defp replay_step(%{event_type: "llm_response", payload: %{"late" => _}}, acc), do: acc
  defp replay_step(%{event_type: "llm_response", payload: %{"superseded" => true}}, acc), do: acc

  defp replay_step(event, {msgs, current_step, pending_calls, summary}) do
    case event.event_type do
      "llm_response" ->
        content = event.payload["content"] || ""
        tool_calls = event.payload["tool_calls"] || []

        assistant_msg =
          if tool_calls != [] do
            %{role: "assistant", content: content, tool_calls: tool_calls}
          else
            %{role: "assistant", content: content}
          end

        {msgs ++ [assistant_msg], event.payload["step"] || current_step, Enum.map(tool_calls, &from_model/1), summary}

      # A call a code-mode program made (`Norns.Tools.Code`): the program's
      # business, not the model's. Its `run_code` call stays pending until
      # the program's own result lands.
      "tool_result" when is_map_key(event.payload, "parent_tool_call_id") ->
        {msgs, current_step, pending_calls, summary}

      "tool_result" ->
        tool_msg =
          %{
            role: "tool",
            tool_call_id: event.payload["tool_call_id"],
            name: event.payload["name"],
            content: event.payload["content"]
          }
          |> Messages.maybe_put(:kind, event.payload["kind"])
          |> Messages.maybe_put(:data, event.payload["data"])

        tool_msg =
          if event.payload["is_error"] do
            Map.put(tool_msg, :is_error, true)
          else
            tool_msg
          end

        {msgs ++ [tool_msg], current_step,
         remove_pending_tool_call(pending_calls, event.payload["tool_call_id"]), summary}

      # What the first dispatch recorded about the call: its idempotency key
      # and the gard it went to. Carried onto the pending call so a resumed
      # dispatch sends the same key the same way, whatever the catalog says
      # (or, before the worker is back, does not say) at the time.
      "tool_call" when event.source == "system" ->
        {msgs, current_step, track_dispatch(pending_calls, event.payload), summary}

      "tool_duplicate" ->
        {msgs, current_step,
         remove_pending_tool_call(pending_calls, event.payload["tool_call_id"]), summary}

      "subagent_launched" when event.source == "system" ->
        {msgs, current_step, track_subagent_launch(pending_calls, event.payload), summary}

      # The folded prefix is gone; the summary stands in for it.
      "context_compacted" ->
        {Enum.drop(msgs, event.payload["dropped"] || 0), current_step, pending_calls,
         event.payload["summary"]}

      # A pending wait remembers when it first started, so a resume sleeps
      # only for what is left rather than the whole duration again. A run
      # resumed every few hours would otherwise never come due. First wins:
      # each resume logs the pause again.
      "waiting_for_timer" when event.source == "system" ->
        {msgs, current_step, track_wait_start(pending_calls, event), summary}

      # The question is re-derived from the still-pending tool call, so the
      # event itself replays as a no-op.
      "waiting_for_user" ->
        {msgs, current_step, pending_calls, summary}

      type when type in ["checkpoint_saved", "checkpoint"] ->
        case event.payload do
          %{"messages" => messages} when is_list(messages) ->
            {Messages.normalize(messages), event.payload["step"], [],
             event.payload["summary"] || summary}

          # A marker: the history is what the fold has built so far.
          _ ->
            {msgs, event.payload["step"] || current_step, pending_calls,
             event.payload["summary"] || summary}
        end

      _ ->
        {msgs, current_step, pending_calls, summary}
    end
  end

  defp sum_token_usage(events) do
    Enum.reduce(events, {0, 0}, fn event, {in_acc, out_acc} ->
      case event do
        %{event_type: type, payload: %{"usage" => usage}}
        when type in ["llm_response", "context_compacted"] and is_map(usage) ->
          {in_acc + (usage["input_tokens"] || 0), out_acc + (usage["output_tokens"] || 0)}

        _ ->
          {in_acc, out_acc}
      end
    end)
  end

  defp track_wait_start(pending_calls, %{payload: payload, inserted_at: inserted_at}) do
    tool_call_id = payload["tool_call_id"]

    Enum.map(pending_calls, fn
      %{"id" => ^tool_call_id, "name" => "wait"} = tc when not is_map_key(tc, "wait_started_at") ->
        Map.put(tc, "wait_started_at", inserted_at)

      tc ->
        tc
    end)
  end

  defp track_dispatch(pending_calls, %{"tool_call_id" => tool_call_id} = payload) do
    Enum.map(pending_calls, fn
      %{"id" => ^tool_call_id} = tc ->
        tc
        |> Messages.maybe_put("idempotency_key", string_or_nil(payload["idempotency_key"]))
        |> then(&if(Map.has_key?(payload, "gard"), do: Map.put(&1, "dispatch_gard", integer_or_nil(payload["gard"])), else: &1))
        |> Messages.maybe_put("dispatch_pack", string_or_nil(payload["pack"]))

      tc ->
        tc
    end)
  end

  defp track_dispatch(pending_calls, _payload), do: pending_calls

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_value), do: nil

  defp remove_pending_tool_call(pending_calls, tool_call_id) do
    Enum.reject(pending_calls, fn tc -> tc["id"] == tool_call_id end)
  end

  # Tag the pending launch with the run it already started, so resume reattaches
  # to that child instead of spawning a second one.
  #
  # The call is normally already pending, carried over from the `llm_response`
  # that requested it — appending here as well is what used to dispatch the
  # launch twice. A snapshot checkpoint (a fork's, or a pre-marker one under
  # `:every_step`) landing between the response and the launch clears the
  # pending list, so there we do have to synthesize the call back. The
  # arguments are lost in that case, but a reattach doesn't need them.
  defp track_subagent_launch(pending_calls, payload) do
    tool_call_id = payload["tool_call_id"]
    child_run_id = parse_run_id(payload["child_run_id"])

    cond do
      is_nil(child_run_id) ->
        pending_calls

      Enum.any?(pending_calls, &(&1["id"] == tool_call_id)) ->
        Enum.map(pending_calls, fn
          %{"id" => ^tool_call_id} = tc -> Map.merge(tc, launch_tags(payload, child_run_id))
          tc -> tc
        end)

      payload["tool"] == "ask_agent" ->
        pending_calls ++
          [
            Map.merge(
              %{"id" => tool_call_id, "name" => "ask_agent", "arguments" => %{"agent" => payload["agent"], "door" => payload["door"]}},
              launch_tags(payload, child_run_id)
            )
          ]

      true ->
        pending_calls ++
          [
            %{
              "id" => tool_call_id,
              "name" => "launch_agent",
              "arguments" => %{"agent_name" => payload["child_agent_name"]},
              "child_run_id" => child_run_id
            }
          ]
    end
  end

  # An ask_agent launch also carries who was asked, where, and the deadline,
  # so a resume keeps the deadline the first dispatch set.
  defp launch_tags(%{"tool" => "ask_agent"} = payload, child_run_id) do
    %{
      "child_run_id" => child_run_id,
      "ask" => %{"agent" => payload["agent"], "door" => payload["door"]},
      "deadline_at" => payload["deadline_at"]
    }
  end

  defp launch_tags(_payload, child_run_id), do: %{"child_run_id" => child_run_id}

  # Event payloads stringify the id; a value that doesn't parse means we have no
  # child to reattach to, and the caller falls back to a fresh launch.
  defp parse_run_id(id) when is_integer(id), do: id

  defp parse_run_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {run_id, ""} -> run_id
      _ -> nil
    end
  end

  defp parse_run_id(_), do: nil
end
