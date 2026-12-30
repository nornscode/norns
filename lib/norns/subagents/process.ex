defmodule Norns.Subagents.Process do
  @moduledoc """
  Durable subagent GenServer. Runs an LLM-tool loop, persisting every step
  as a RunEvent so it can resume after a crash.

  ## Idle lifecycle

  A process outlives its runs, and one is started for every conversation,
  so an idle one must not hold memory forever. Every `idle_check_ms` it
  looks at itself. When it is quiescent (`:idle`, nothing taken in, no
  steer or debounce) it hibernates, which drops its garbage. When it has
  been quiescent for `idle_stop_ms` it stops with reason `:normal`, which
  nothing restarts. Everything it holds that outlives a run is already
  saved on the conversation, and the next message loads it again.

  It never stops while a run is under way or parked (`ask_human`, `wait`,
  a child, a worker), or while a message waits in its mailbox. LLM calls
  it gave up on (`abandoned_llm`) do not hold it: before it stops it hands
  them to `Norns.Subagents.LateUsage` and has the worker registry send
  their answers there, so a late answer's usage is still logged once
  (`docs/reliability-g7.md`). That handoff is only for this stop. A process
  that dies takes its calls with it.

      config :norns, Norns.Subagents.Process,
        idle_check_ms: 30_000,
        idle_stop_ms: 900_000        # nil: hibernate, never stop

  `:normal` is the only reason this module stops on its own. A caller whose
  call meets that exit was never served, so `Norns.Subagents.Registry`
  starts a new process and sends again.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Norns.{Subagents, Conversations, Runs}
  alias Norns.Subagents.{SubagentDef, ContextWindow, HistoryDelta, LateUsage, Messages, Policy, Replay, SubagentConversation, SubagentPolicy, ToolPolicy}
  alias Norns.Runs.Introspection
  alias Norns.Runtime.{Content, ErrorPolicy, Errors, Events}
  alias Norns.Workers.WorkerRegistry
  alias Norns.Tools.{Builtins, Catalog, Idempotency, OnDemand, Tool}
  alias Norns.Tools.Code, as: CodeMode
  @idle_defaults [idle_check_ms: 30_000, idle_stop_ms: 900_000]

  # Norns.Tools.Code.name(), for matching in a pattern.
  @code_tool "run_code"
  @task_timeout_ms 300_000  # 5 minutes
  # A burst keeps the debounce window open at most this many windows long.
  @burst_cap 4
  @superseded_message "Superseded by a newer message"

  # -- Public API --

  def start_link(opts) do
    subagent_id = Keyword.fetch!(opts, :subagent_id)
    account_id = Keyword.fetch!(opts, :account_id)
    conversation_key = Keyword.get(opts, :conversation_key, "default")
    name = {:via, Registry, {Norns.SubagentRegistry, {account_id, subagent_id, conversation_key}}}

    # Checked here, in the caller, so a refusal is an `{:error, _}` and not
    # an exit that takes the caller down with it.
    with :ok <- owned(account_id, subagent_id, Keyword.get(opts, :resume_run_id)) do
      GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  # A process runs one account's subagent, and a resumed run must be that
  # subagent's, in its account and Agent. Anything else stops here, before
  # a worker, a tool or a model is reached.
  defp owned(account_id, subagent_id, resume_run_id) do
    case Norns.Repo.get(Norns.Subagents.Subagent, subagent_id) do
      %Norns.Subagents.Subagent{account_id: ^account_id} = subagent -> run_of(subagent, resume_run_id)
      _ -> {:error, :not_found}
    end
  end

  defp run_of(_subagent, nil), do: :ok

  defp run_of(subagent, run_id) do
    case Norns.Repo.get(Norns.Runs.Run, run_id) do
      %{account_id: account_id, subagent_id: subagent_id, agent_id: agent_id}
      when account_id == subagent.account_id and subagent_id == subagent.id and agent_id == subagent.agent_id ->
        :ok

      _ ->
        {:error, :run_not_found}
    end
  end

  @doc """
  Start a run on this subagent.

  Options:

    * `:context` — extra context map merged into the run input
    * `:parent_run_id` / `:depth` — lineage, set when this run is a sub-agent
      launched by another run. Absent for user-initiated runs.
    * `:trigger_type` — what started the run: `"message"` (default) or
      `"schedule"` (cron trigger) or `"event"` (event trigger).
    * `:origin` — what started the run, stored on it as `origin` (see
      `Norns.Runs.Run`); its `"run_id"` also becomes `origin_run_id`.
    * `:gard_id` — bind this run to a gard: all tool dispatch goes only to
      workers in that gard. Per-run, not per-process.
    * `:interject` — when a run is already under way, take the message
      into it instead of refusing as busy. It is logged at once
      (`user_message`) and joins the history before the run's next LLM
      call; if the run ends first, it starts the next run. Ignored for a
      launch or a scheduled message, and while parked on `ask_human`,
      where a message is the answer.
    * `:input_policy` — `"queue"`, `"steer"` or `"interrupt"`, for this
      message only; otherwise the subagent's `model_config` decides. See
      "Input policy" below.

  ## Input policy

  What a person's message does when the conversation is already working.
  Launches and scheduled messages are never steered: they are refused as
  busy, as before.

    * `queue` (default) — as above: taken in with `:interject`, else busy.
    * `steer` — the run under way is superseded: it ends with status
      `superseded`, a `run_superseded` event and a `:superseded` broadcast
      (`run.superseded` for run webhooks), and nothing it would have said is
      delivered. A new run starts with every message it left unanswered.
      The reply names the new run.
    * `interrupt` — the run is superseded the same way and nothing starts;
      the message stays in the conversation for its next run. The reply
      names the superseded run.

  A run waiting on tool calls is not cut off mid-call: the message is taken
  in and the run is superseded once the calls are back, so a side effect a
  worker carried out is recorded, not lost. An LLM call in flight is
  abandoned at once; when its answer arrives its usage is logged on the
  superseded run (cost stays honest) and the answer goes nowhere. A cancel
  and an LLM timeout abandon a call in flight the same way. If the
  supersede fails, the message falls back to `queue`: it joins the run
  under way, and a `supersede_failed` event says why.

  `debounce_ms` (in `model_config`; default 1500 under steer and
  interrupt, 0 under queue) holds a new run that long before its first LLM
  call, and every message in that window joins it, so a burst of messages
  becomes one run. Each message restarts the window, up to
  #{@burst_cap}x it in all.

  `content` is whatever the caller's client and worker agree it is — a
  string, an opaque block, or a list of blocks when a turn carries a
  picture as well as words. The orchestrator routes on the envelope and
  never reads it (`decision-log.md` § Content is opaque), so it does not
  get to have an opinion about its shape either.
  """
  def send_message(pid, content, opts \\ []) when not is_nil(content) do
    lineage =
      opts
      |> Keyword.take([:context, :parent_run_id, :depth, :trigger_type, :gard_id, :interject, :origin, :input_policy, :group_id])
      |> Keyword.put_new(:depth, 0)

    GenServer.call(pid, {:send_message, content, lineage}, 10_000)
  end

  def get_state(pid) do
    GenServer.call(pid, :get_state)
  end

  @doc """
  Deliver a human's answer to a subagent parked in `:waiting` on `ask_human`.

  `expect` says which question the answer is for, so a late or repeated
  answer cannot close a newer one:

    * `:run_id` — the run the answer is for. Another run in the same
      conversation is refused with `{:error, :not_waiting}`.
    * `:question_id` — the question (`Norns.Runs.question_id/2`, as the
      `waiting_for_user` broadcast and the run's `waiting_for` give it).
      Another open question is refused with `{:error, {:stale_question,
      open}}`.
    * `:tool_call_id` — the question by its worker id. Refused as stale when
      the open question has another; refused with `{:error,
      {:question_required, open}}` when the run has asked more than one
      question under this id, since it cannot say which.
    * Neither: taken only while the open question is the only one the run
      has asked; otherwise a repeat of an earlier answer would look the same
      as a new one, so it is `{:error, {:question_required, open}}`.

  A key that is present must be a non-empty string: anything else is
  `{:error, {:invalid_question_id, key}}`, never read as left out. `open` is
  the question this process holds (`question`, `tool_call_id`,
  `question_id`, `asked_at`), read at the refusal, not after it.

  A refusal changes nothing. With no `expect` (the two-argument form, for
  internal callers that hold the process themselves) it answers whatever
  question is open, and replies `:ok`; with one, `{:ok, open}` names the
  question it answered.
  """
  def reply_to_human(pid, answer, expect \\ nil) when is_binary(answer) or is_map(answer) do
    case expect do
      nil -> GenServer.call(pid, {:reply_to_human, answer}, 10_000)
      expect -> GenServer.call(pid, {:reply_to_human, answer, Map.new(expect)}, 10_000)
    end
  end

  @doc """
  Answer a call parked until the person signed `provider` in (`Norns.OAuth`).
  Only when the process is parked on `run_id`: a sign-in link names the run
  it was made for, and a later run of the conversation is not that run.
  """
  def credential_connected(pid, run_id, provider, answer) do
    GenServer.call(pid, {:credential_connected, run_id, provider, answer}, 10_000)
  end

  @doc """
  Stop the run under way, if it is `run_id`. The run fails with the policy
  code `cancelled`, the usual failure broadcast goes out (dashboard, subagent
  channel, run webhooks), and the process goes idle for its next message.
  A task already with a worker finishes there; its result arrives as a stale
  `task_result` and is dropped. `{:error, :not_running}` when idle or on
  another run.
  """
  def cancel(pid, run_id) do
    GenServer.call(pid, {:cancel, run_id}, 10_000)
  end

  # -- Callbacks --

  @impl true
  def init(opts) do
    subagent_id = Keyword.fetch!(opts, :subagent_id)
    account_id = Keyword.fetch!(opts, :account_id)
    conversation_key = Keyword.get(opts, :conversation_key, "default")
    resume_run_id = Keyword.get(opts, :resume_run_id)

    subagent = Subagents.get_subagent!(subagent_id)

    explicit_tools = Keyword.get(opts, :tools, [])
    max_steps_override = Keyword.get(opts, :max_steps)

    subagent_def =
      Keyword.get_lazy(opts, :subagent_def, fn ->
        worker_tools = WorkerRegistry.available_tools(account_id, agent: subagent.agent_id)
        tools = explicit_tools ++ worker_tools

        def_opts = [tools: tools]
        base_def = SubagentDef.from_subagent(subagent, def_opts)

        if max_steps_override, do: %{base_def | max_steps: max_steps_override}, else: base_def
      end)

    state = %{
      subagent_id: subagent_id,
      account_id: account_id,
      conversation_key: conversation_key,
      subagent: subagent,
      subagent_def: subagent_def,
      explicit_tools: explicit_tools,
      max_steps_override: max_steps_override,
      conversation: nil,
      messages: [],
      step: 0,
      retry_count: 0,
      run: nil,
      status: :idle,
      pending_llm_task: nil,
      pending_tool_tasks: nil,
      task_timer: nil,
      pending_subagents: %{},
      pending_human: nil,
      # The step's results already in hand while a `wait` sleeps; the timer
      # message carries them too, but a cancel needs them from state.
      pending_wait: nil,
      gard_id: nil,
      resume_action: nil,
      # The LLM worker connection that holds this run's history, and the
      # list it was last sent, so the next step can send the change only
      # (HistoryDelta). nil until a caching worker has served the run.
      llm_cache: nil,
      test_pid: Keyword.get(opts, :test_pid),
      # Hooks a test names to be stopped at, beyond the ones every test_pid
      # gets (`opt_in_hook/3`).
      test_hooks: Keyword.get(opts, :test_hooks, []),
      input_tokens: 0,
      output_tokens: 0,
      # Compaction (context_policy): the running summary of folded history,
      # the input-token count of the last LLM response, and the compaction
      # task in flight, if any.
      summary: nil,
      last_input_tokens: nil,
      # The input tokens of the last LLM call made in this conversation (the
      # whole prompt), kept on the conversation as its `token_estimate` so a
      # goal's rollover (`maybe_roll_over/1`) judges by what the provider
      # counted rather than a guess from the messages.
      context_tokens: nil,
      pending_compaction: nil,
      # Messages taken in while the run worked (`:interject`), oldest first,
      # waiting for the next LLM call or the next run.
      interjections: [],
      # Input policy (see moduledoc): a supersede waiting for the step's tool
      # calls to come back (`%{policy, opts}`), the debounce window of a run
      # not yet sent to the model (`%{ms, deadline}`), and LLM calls given
      # up on (the run superseded or cancelled, or the call timed out) whose
      # answers have not come back (task id -> run id, step, reason, model
      # asked for, whether it was a compaction), so
      # their usage is still logged, once, on the run that made them.
      steer: nil,
      debounce: nil,
      abandoned_llm: %{},
      # Idle lifecycle (see moduledoc): `{mark, since}` while quiescent,
      # where a new run or a message into the conversation changes `mark`.
      idle: nil
    }

    state = load_conversation_state(state)
    arm_idle_check()

    # A process starting on a conversation takes up the run already active
    # in it, if one is: the run a dead process held, which its next message
    # must meet rather than a second run beside it (`docs/run-recovery.md`).
    resume_run_id =
      case resume_run_id do
        nil -> with({:one, id} <- adoptable(state), do: id, else: (_ -> nil))
        id -> id
      end

    if resume_run_id do
      {:ok, state, {:continue, {:resume, resume_run_id}}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_call({:send_message, content, opts}, from, %{status: :idle} = state) do
    case adoptable(state) do
      :none ->
        case start_run(state, content, opts) do
          {:ok, state} ->
            opt_in_hook(state, :before_send_reply, %{run_id: state.run.id})

            case debounce_ms(state, opts) do
              0 -> {:reply, {:ok, state.run.id}, state, {:continue, :llm_loop}}
              ms -> {:reply, {:ok, state.run.id}, begin_debounce(state, ms)}
            end

          {:error, :busy} ->
            {:reply, {:error, :busy}, state}
        end

      # The conversation has a run this process does not hold (its process
      # died, and this one was already here). Take it up first, then answer
      # the message against it, as a message to the run's own process would
      # be: the resume's continues all run before the message comes back.
      {:one, run_id} ->
        if Keyword.get(opts, :adopted) do
          {:reply, {:error, :busy}, state}
        else
          send(self(), {:deferred_send, from, content, Keyword.put(opts, :adopted, true)})
          {:noreply, state, {:continue, {:resume, run_id}}}
        end

      {:many, _ids} ->
        {:reply, {:error, :busy}, state}

      {:gated, _id, _reason} ->
        {:reply, {:error, :busy}, state}
    end
  end

  # A run still in its debounce window has not asked the model anything:
  # whatever a person says now is part of the same burst, under any policy.
  def handle_call({:send_message, content, opts}, _from, %{status: :debouncing, run: run} = state) do
    if person?(opts) do
      {:reply, {:ok, run.id}, state |> take_in(content) |> rearm_debounce()}
    else
      Logger.warning("Agent #{state.subagent_id} received message while debouncing, ignoring")
      {:reply, {:error, :busy}, state}
    end
  end

  # A message arriving while parked on ask_human is the answer. Conversational
  # clients (a Slack bot, a chat UI) shouldn't have to track subagent state and
  # switch endpoints mid-conversation — the human just replies.
  #
  # Except when it is not from a human. A sub-subagent launch into a conversation
  # that is parked (a `per_parent` child, see SubagentConversation) would
  # otherwise land as the answer to the child's question — and a harness that
  # asks permission through ask_human would read the parent's instructions as
  # the user saying yes. A launch is refused as busy; the question stays open.
  #
  # A trigger (cron or event) is not a human either. Firing into a conversation it shares
  # with a chat, its message would close whatever question was open there with
  # the trigger's own text. It is refused the same way and that firing is
  # skipped, as it is when the conversation is busy working.
  def handle_call({:send_message, content, opts}, _from, %{status: :waiting, pending_human: pending} = state)
      when not is_nil(pending) do
    cond do
      launch?(opts) ->
        Logger.warning("Agent #{state.subagent_id} refused a sub-agent launch while waiting on a human")
        {:reply, {:error, :busy}, state}

      scheduled?(opts) ->
        Logger.warning("Agent #{state.subagent_id} refused a scheduled message while waiting on a human")
        {:reply, {:error, :busy}, state}

      notice?(opts) ->
        {:reply, {:error, :busy}, state}

      true ->
        deliver_human_answer(state, content, {:ok, state.run.id})
    end
  end

  # A person speaking while the run works. Refusing as busy would make the
  # client hold the message until the run ends, and the person wait on a
  # slow turn to say something it could have used. Logged now, so a resume
  # finds it; it joins the history at the next LLM call (`dispatch_llm`),
  # where the last step's tool results are complete, or starts the next run
  # if this one ends first (`finish_run`). The reply names the run under way.
  def handle_call({:send_message, content, opts}, _from, %{run: %{} = run} = state) do
    policy = input_policy(state, opts)

    cond do
      policy in [:steer, :interrupt] and person?(opts) ->
        steer(state, content, opts, policy)

      Keyword.get(opts, :interject, false) and person?(opts) ->
        {:reply, {:ok, run.id}, take_in(state, content)}

      # A child's result while the lead works: it joins the next LLM call,
      # or starts the next run if this one ends first.
      notice?(opts) ->
        {:reply, {:ok, run.id}, take_in(state, content)}

      true ->
        Logger.warning("Agent #{state.subagent_id} received message while #{state.status}, ignoring")
        {:reply, {:error, :busy}, state}
    end
  end

  def handle_call({:send_message, _content, _opts}, _from, state) do
    Logger.warning("Agent #{state.subagent_id} received message while #{state.status}, ignoring")
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:reply_to_human, answer}, _from, %{status: :waiting, pending_human: pending} = state)
      when not is_nil(pending) do
    deliver_human_answer(state, answer, :ok)
  end

  # An explicit reply names its run, and may name its question. A reply for
  # an earlier run of this conversation, or for a question this run already
  # had answered, is refused before anything is logged: it must not become
  # the answer to the question open now (docs/reliability.md, guarantee 1).
  def handle_call({:reply_to_human, answer, expect}, _from, %{status: :waiting, pending_human: pending, run: %{id: run_id}} = state)
      when not is_nil(pending) do
    open = open_question(pending)
    question_id = Map.get(expect, :question_id)
    tool_call_id = Map.get(expect, :tool_call_id)

    cond do
      Map.has_key?(expect, :run_id) and expect.run_id != run_id ->
        {:reply, {:error, :not_waiting}, state}

      bad = Enum.find([:question_id, :tool_call_id], &invalid_question_ref?(expect, &1)) ->
        {:reply, {:error, {:invalid_question_id, bad}}, state}

      question_id && question_id != open["question_id"] ->
        {:reply, {:error, {:stale_question, open}}, state}

      tool_call_id && tool_call_id != pending.tool_call_id ->
        {:reply, {:error, {:stale_question, open}}, state}

      question_id ->
        deliver_human_answer(state, answer, {:ok, open})

      # Read from the log, so these hold across a restart. The worker's id
      # names the open question only if that is the one question logged under it.
      tool_call_id && for({qid, ^tool_call_id} <- Runs.questions(run_id), do: qid) != [open["question_id"]] ->
        {:reply, {:error, {:question_required, open}}, state}

      tool_call_id ->
        deliver_human_answer(state, answer, {:ok, open})

      # No question named, and this run has asked more than one: a retry of
      # the answer to an earlier question would land here too.
      is_nil(open["question_id"]) or Runs.question_ids(run_id) != [open["question_id"]] ->
        {:reply, {:error, {:question_required, open}}, state}

      true ->
        deliver_human_answer(state, answer, {:ok, open})
    end
  end

  # A person finished signing in for the call this run is parked on. Only
  # answers a park on that same app, in that same run: an open ask_human is
  # not this, and neither is a later run parked on the same app.
  def handle_call({:credential_connected, run_id, provider, answer}, _from,
        %{status: :waiting, run: %{id: run_id}, pending_human: %{credential: provider}} = state)
      when is_binary(provider) do
    deliver_human_answer(state, answer, :ok)
  end

  def handle_call({:credential_connected, _run_id, _provider, _answer}, _from, state) do
    {:reply, {:error, :not_waiting}, state}
  end

  def handle_call({:reply_to_human, _answer}, _from, state) do
    {:reply, {:error, :not_waiting}, state}
  end

  def handle_call({:reply_to_human, _answer, _expect}, _from, state) do
    {:reply, {:error, :not_waiting}, state}
  end

  def handle_call({:cancel, run_id}, _from, %{run: %{id: run_id}, status: status} = state)
      when status != :idle do
    # The wait timer and the task timeout share `task_timer`; a stale
    # `timer_complete` has no clause outside :waiting_timer, so it must go.
    cancel_timer(state.task_timer)

    # Settle before the pending state is cleared: the results already in hand
    # live there, and calls that did come back must not be recorded as failed.
    state = settle_open_tool_calls(state, Norns.Runs.Cancel.error().message)

    # An LLM call in flight was paid for: its answer is logged on this run
    # when it comes, and goes nowhere else.
    state = abandon_llm_task(state, "cancelled")

    state = %{
      state
      | pending_llm_task: nil,
        pending_tool_tasks: nil,
        task_timer: nil,
        pending_human: nil,
        pending_wait: nil,
        pending_subagents: %{},
        pending_compaction: nil,
        # A cancel is the person's word on the run; what they said into it
        # goes with it rather than starting another.
        interjections: [],
        steer: nil,
        debounce: nil
    }

    # A tool call still queued for a worker that is not here would otherwise
    # be carried out when the worker arrives, for a result nobody wants.
    Norns.Workers.TaskQueue.drop(state.account_id, self())

    {:reply, :ok, complete_with_error(state, Norns.Runs.Cancel.error(), "terminal")}
  end

  def handle_call({:cancel, _run_id}, _from, state) do
    {:reply, {:error, :not_running}, state}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    reply = %{
      subagent_id: state.subagent_id,
      conversation_id: state.conversation && state.conversation.id,
      conversation_key: state.conversation_key,
      run_id: state.run && state.run.id,
      status: state.status,
      step: state.step,
      message_count: length(state.messages),
    }

    {:reply, reply, state}
  end

  # Present but not a non-empty string. Absent is fine; this is not.
  defp invalid_question_ref?(expect, key) do
    case Map.fetch(expect, key) do
      :error -> false
      {:ok, value} -> not (is_binary(value) and value != "")
    end
  end

  # The question this process is parked on, as the run's `waiting_for` shows it.
  defp open_question(pending) do
    %{
      "question" => pending.question,
      "tool_call_id" => pending.tool_call_id,
      "question_id" => Map.get(pending, :question_id),
      "asked_at" => Map.get(pending, :asked_at)
    }
  end

  # Not a sub-agent launch and not a trigger: someone talking.
  defp person?(opts), do: not launch?(opts) and not scheduled?(opts) and not notice?(opts)

  # A finished child's result coming back to the run that launched it
  # without waiting (`Norns.Subagents.ChildNotice`).
  defp notice?(opts), do: Keyword.get(opts, :trigger_type) == "child"

  # Lineage is only ever set by launch_subagent; depth covers a launch whose
  # parent run id was somehow nil.
  defp launch?(opts), do: not is_nil(Keyword.get(opts, :parent_run_id)) or Keyword.get(opts, :depth, 0) > 0

  # Only `Norns.Triggers` sends these (a schedule or an event firing); no API
  # caller can set them. Neither is a person.
  defp scheduled?(opts), do: Keyword.get(opts, :trigger_type) in ["schedule", "event"]

  # Resolve the parked ask_human call with the human's answer and resume.
  # Shared by the dedicated reply call and by a plain message arriving while
  # the subagent is parked.
  defp deliver_human_answer(%{pending_human: pending} = state, answer, reply_value) do
    name = Map.get(pending, :name) || "ask_human"

    append(state.run, Events.tool_result(%{
      "tool_call_id" => pending.tool_call_id,
      "name" => name,
      "content" => answer,
      "is_error" => false,
      "step" => state.step
    }))

    broadcast(state, :tool_result, %{
      tool_call_id: pending.tool_call_id,
      name: name,
      content: answer
    })

    answer_result = %{
      role: "tool",
      tool_call_id: pending.tool_call_id,
      name: name,
      content: answer
    }

    all_results = pending.pending_results ++ [answer_result]
    {:ok, run} = Runs.update_run(state.run, %{status: "running"})
    state = %{state | run: run, pending_human: nil}

    case handle_pause_or_continue(state, [], [], all_results, pending.log_calls?) do
      {:noreply, new_state} -> {:reply, reply_value, new_state}
      {:noreply, new_state, continue} -> {:reply, reply_value, new_state, continue}
    end
  end

  @impl true
  def handle_continue(:llm_loop, state) do
    state = refresh_subagent_def(state)
    max_steps = state.subagent_def.max_steps

    cond do
      state.step >= max_steps ->
        {:noreply, complete_with_error(state, "Max steps (#{max_steps}) exceeded")}

      over = over_budget(state) ->
        {:noreply, fail_over_budget(state, over)}

      over = goal_over_budget(state) ->
        {:noreply, fail_goal_over_budget(state, over)}

      over = group_over_budget(state) ->
        {:noreply, fail_group_over_budget(state, over)}

      refusal = limits_refusal(state) ->
        {:noreply, fail_refused(state, refusal)}

      compaction = compaction_needed(state) ->
        dispatch_compaction(state, compaction)

      true ->
        dispatch_llm(state)
    end
  end

  # The run is claimed before anything else (`Registry.claim_run/1`), and
  # its log's end is read under the run's lock after that, so an orphan end
  # (`Runs.Cancel.end_orphan/3`) either committed before this read, and the
  # run is settled on it, or is refused because of the claim. A run another
  # live process holds is left to it.
  def handle_continue({:resume, run_id}, state) do
    with :ok <- Norns.Subagents.Registry.claim_run(run_id),
         {:ok, resumed_state} <- Replay.rebuild_state(run_id, state) do
      case locked_terminal_event(run_id) do
        nil -> resume_from_log(resumed_state, run_id)
        ended -> {:noreply, settle_ended_run(%{resumed_state | resume_action: nil}, ended)}
      end
    else
      {:error, {:held, pid}} ->
        Logger.warning("Run #{run_id} is already held by #{inspect(pid)}; not resuming it here")
        {:stop, {:shutdown, :run_held}, state}

      {:error, reason} ->
        Logger.error("Failed to resume run #{run_id}: #{inspect(reason)}")
        {:stop, {:resume_failed, reason}, state}
    end
  end

  # A model's calls, fresh from its response: only replay may add the
  # fields dispatch acts on beyond the call itself (`Replay.from_model/1`).
  def handle_continue({:execute_tools, tool_use_blocks}, state) do
    dispatch_tool_execution(state, Enum.map(tool_use_blocks, &Replay.from_model/1), true)
  end

  def handle_continue({:resume_tools, tool_use_blocks}, state) do
    dispatch_tool_execution(state, tool_use_blocks, false)
  end

  defp locked_terminal_event(run_id) do
    {:ok, event} =
      Norns.Repo.transaction(fn ->
        Runs.lock_run!(run_id)
        Runs.terminal_event(run_id)
      end)

    event
  end

  defp resume_from_log(resumed_state, run_id) do
    # A run that died between its insert and its start is under way now.
    resumed_state =
      case resumed_state.run do
        %{status: "pending"} = run ->
          {:ok, run} = Runs.update_run(run, %{status: "running"})
          %{resumed_state | run: run}

        _ ->
          resumed_state
      end

    broadcast(resumed_state, :agent_resumed, %{run_id: run_id})
    action = resumed_state.resume_action || :llm_loop
    {:noreply, %{resumed_state | resume_action: nil}, {:continue, action}}
  end

  # Re-reads the subagent record before every LLM dispatch so REST updates to
  # model/system_prompt/max_steps/etc. take effect on the next step, without
  # requiring the process to be restarted.
  defp refresh_subagent_def(state) do
    subagent = Subagents.get_subagent!(state.subagent_id)
    base_def = SubagentDef.from_subagent(subagent, tools: state.explicit_tools)

    subagent_def =
      if state.max_steps_override, do: %{base_def | max_steps: state.max_steps_override}, else: base_def

    %{state | subagent: subagent, subagent_def: subagent_def}
  end

  # A worker's tool goes to the worker that advertised it. In a gard-bound
  # run that is the gard's worker for the gard's tools and a no-gard worker
  # for the account-wide ones; the offered list carries the answer. Anything
  # else — a tool the subagent's def handed it directly, or a name no worker is
  # serving right now (one dropped between offer and dispatch, or before a
  # resume) — is dispatched on the run's gard, which is the strict choice:
  # it queues for the gard's worker rather than reaching past it.
  #
  # A call resumed from the log goes where its first dispatch went
  # (`dispatch_gard`, see Replay): the worker that may have done it is the
  # one that can answer for it, and an empty catalog during recovery cannot
  # say which worker that was.
  defp tool_gard(_offered, %{"dispatch_gard" => gard}, _state), do: gard

  defp tool_gard(offered, tc, state) do
    case Enum.find(offered, &(&1.name == tc["name"])) do
      %Tool{source: {:remote, _}, gard: gard} -> gard
      _ -> state.gard_id
    end
  end

  # A call resumed from the log carries the key its first dispatch recorded
  # (Replay): that key is the call's name to the worker, and recomputing it
  # from the catalog gives no key at all while the worker is not back yet.
  defp idempotency_keys(state, blocks, offered) do
    Map.new(blocks, fn
      %{"idempotency_key" => key} = tc when is_binary(key) ->
        {tc["id"], %{run_id: state.run.id, step: state.step, tool_call_id: tc["id"], tool_name: tc["name"], side_effect?: true, idempotency_key: key}}

      tc ->
        case destination_tool(state, offered, tc) do
          nil -> {tc["id"], %{}}
          tool -> {tc["id"], Idempotency.context(state.run, state.step, tc, tool)}
        end
    end)
  end

  # The audit half of idempotency: the side effect did not happen twice, and
  # the log should say so rather than showing a second result that looks like
  # a second call. `original_event_sequence` is filled in when core can point
  # at the earlier result in this run; after a crash it usually cannot, since
  # the reason the call was re-dispatched is that the result never landed.
  defp idempotency_key(pending, tc) do
    pending |> Map.get(:idempotency_keys, %{}) |> Map.get(tc["id"], %{}) |> Map.get(:idempotency_key)
  end

  defp record_duplicate(state, tc, key) do
    original = key && Runs.find_duplicate_side_effect(state.run.id, key)

    append(
      state.run,
      Events.tool_duplicate(
        Messages.maybe_put(
          %{
            "tool_call_id" => tc["id"],
            "name" => tc["name"],
            "idempotency_key" => key,
            "step" => state.step,
            "resolution" => "reused_worker_result"
          },
          "original_event_sequence",
          original && original.sequence
        )
      )
    )
  end

  defp dispatch_tool_execution(state, tool_use_blocks, log_calls?) do
    # Enforce the tool policy at dispatch, not just at advertisement — the
    # model can name a tool it was never offered, or the policy can have
    # changed mid-conversation. This runs before built-ins are intercepted
    # so a withheld built-in is denied rather than executed.
    packs = tool_packs(state)

    # find_tools exists only for a subagent that loads tools on demand;
    # anywhere else the name falls through to the policy like any other.
    {find_blocks, tool_use_blocks} =
      if OnDemand.enabled?(state.subagent_def.tool_policy),
        do: Enum.split_with(tool_use_blocks, &(&1["name"] == OnDemand.name())),
        else: {[], tool_use_blocks}

    # run_code exists only for a subagent in code mode (Norns.Tools.Code);
    # it is authorized by turning code mode on, not by the allowlist, and
    # each call the program makes is authorized on its own.
    {code_blocks, tool_use_blocks} =
      if CodeMode.enabled?(state.subagent_def.tool_policy),
        do: Enum.split_with(tool_use_blocks, &(&1["name"] == CodeMode.name())),
        else: {[], tool_use_blocks}

    {denied_blocks, tool_use_blocks} =
      Enum.split_with(tool_use_blocks, fn block ->
        Policy.authorize(state.subagent_def, block["name"], call_policy_ctx(state, packs, block)) != :ok
      end)

    {wait_blocks, remaining} =
      Enum.split_with(tool_use_blocks, fn block -> block["name"] == "wait" end)

    {ask_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] == "ask_human" end)

    {list_subagents_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] == "list_agents" end)

    {inspect_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] in ["inspect_run" | Norns.Tools.Builtins.history_names()] end)

    {schedule_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] in Norns.Tools.Builtins.schedule_names() end)

    {goal_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] in Norns.Tools.Builtins.goal_names() end)

    {publish_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] in Norns.Tools.Builtins.event_names() end)

    {launch_subagent_blocks, remaining} =
      Enum.split_with(remaining, fn block -> block["name"] == "launch_agent" end)

    {ask_agent_blocks, regular_blocks} =
      Enum.split_with(remaining, fn block -> block["name"] == "ask_agent" end)

    denied_results = resolve_denied_tools(state, denied_blocks, log_calls?, packs)

    # Resolve list_subagents synchronously — results go into the pool immediately
    list_subagents_results = resolve_list_subagents(state, list_subagents_blocks, log_calls?)

    # inspect_run / history_* read the event log, so they resolve here too
    inspect_results = resolve_inspect_runs(state, inspect_blocks, log_calls?)

    # schedule / list_schedules / cancel_schedule write and read triggers
    schedule_results = resolve_schedules(state, schedule_blocks, log_calls?)

    # goal_read / goal_update / milestone_complete read and write the goal
    goal_results = resolve_goals(state, goal_blocks, log_calls?)

    # publish writes to the event bus
    publish_results = resolve_publish(state, publish_blocks, log_calls?)

    find_results = resolve_find_tools(state, find_blocks, log_calls?)

    # Resolve launch_subagent — may produce immediate error results or async pending tasks
    {launch_results, launch_pending, state} =
      resolve_launch_subagents(state, launch_subagent_blocks, log_calls?)

    # ask_agent — a launch into another Agent, through a grant
    {ask_agent_results, ask_agent_pending, state} =
      resolve_ask_agents(state, ask_agent_blocks, log_calls?)

    launch_pending = launch_pending ++ ask_agent_pending

    # Two workers serving this agent with different definitions of one
    # name: the tool is not offered, and a call to it (the model can name
    # one from history) is refused rather than sent to either.
    {conflicted_blocks, regular_blocks} = split_conflicted(state, regular_blocks)
    denied_results = denied_results ++ resolve_conflicted_tools(state, conflicted_blocks, log_calls?)

    sync_results =
      denied_results ++ list_subagents_results ++ inspect_results ++ schedule_results ++ goal_results ++ publish_results ++ find_results ++
        launch_results ++
        ask_agent_results

    # Idempotency keys are derived from the run, the step, and the tool call
    # id — all of which survive in the log — so a call re-dispatched after a
    # crash carries the same key it carried the first time. That is the whole
    # mechanism: core does not know whether the side effect happened, and the
    # key is what lets the worker answer.
    #
    # Resolved against the tools actually on offer, not just the def's own:
    # `side_effect` is a worker's declaration about its tool, and reading it
    # from the wrong list is how this silently applied to nothing.
    offered =
      Catalog.for_account(state.account_id,
        extra: state.subagent_def.tools,
        gard: state.gard_id,
        agent: subagent_agent(state)
      )
    keys = idempotency_keys(state, regular_blocks, offered)

    # A program needs a worker that runs code; without one, say so now
    # rather than queue the call until the step times out.
    {code_blocks, no_code_worker} =
      Enum.split_with(code_blocks, fn _ -> Enum.any?(offered, &(&1.name == CodeMode.name() and match?({:remote, _}, &1.source))) end)

    if log_calls? do
      Enum.each(code_blocks ++ no_code_worker, fn tc ->
        append(state.run, Events.tool_call(%{"tool_call_id" => tc["id"], "name" => tc["name"], "arguments" => tc["arguments"] || %{}, "step" => state.step}))
        broadcast(state, :tool_call, %{name: tc["name"], arguments: tc["arguments"]})
      end)
    end

    code_unavailable =
      Enum.map(no_code_worker, fn tc ->
        make_tool_result(state, tc, tc["name"], "No worker that runs code is connected, so run_code is unavailable. Call the tools directly.", true, %{})
      end)

    # Personal sign-ins (Norns.OAuth): a tool that acts with the person's own
    # account gets their access token, or the run parks on it and asks them
    # to sign in, the way ask_human parks.
    {regular_blocks, credential_results, ask_blocks} =
      resolve_sign_ins(state, regular_blocks, offered, ask_blocks, log_calls?)

    sync_results = sync_results ++ credential_results ++ code_unavailable

    # Log tool_call events for regular (worker-dispatched) blocks
    if log_calls? do
      Enum.each(regular_blocks, fn tc ->
        idempotency = Map.get(keys, tc["id"], %{})

        append(
          state.run,
          Events.tool_call(%{
            "tool_call_id" => tc["id"],
            "name" => tc["name"],
            "arguments" => tc["arguments"],
            "step" => state.step,
            "side_effect" => Map.get(idempotency, :side_effect?, false),
            "idempotency_key" => Map.get(idempotency, :idempotency_key),
            # Where the call is sent and the pack it was allowed by, so a
            # resume sends it there again and judges it by that pack while
            # its worker is not back.
            "gard" => tool_gard(offered, tc, state),
            "pack" => tool_pack(offered, tc["name"])
          })
        )

        broadcast(state, :tool_call, %{name: tc["name"], arguments: tc["arguments"]})
      end)
    end

    maybe_invoke_test_hook(state, :after_tool_call_persisted, %{blocks: regular_blocks, step: state.step})

    all_async_blocks = regular_blocks
    has_async = all_async_blocks != [] or launch_pending != [] or code_blocks != []

    if has_async do
      worker_pending =
        Enum.map(all_async_blocks, fn tc ->
          key = keys |> Map.get(tc["id"], %{}) |> Map.get(:idempotency_key)
          {dispatch_worker_call(state, offered, tc, key), {:worker, tc}}
        end) ++
          Enum.map(code_blocks, fn tc -> {dispatch_code(state, offered, tc), {:worker, tc}} end)

      all_pending = worker_pending ++ launch_pending

      timer = Process.send_after(self(), {:task_timeout, :tools}, @task_timeout_ms)

      {:noreply,
       %{
         state
         | status: :awaiting_tools,
           task_timer: timer,
           pending_tool_tasks: %{
             tasks: Map.new(all_pending),
             results: Map.new(sync_results, fn r -> {r.tool_call_id, r} end),
             wait_blocks: wait_blocks,
             ask_blocks: ask_blocks,
             log_calls?: log_calls?,
             idempotency_keys: keys,
             dispatched_at: System.monotonic_time(:millisecond)
           }
       }}
    else
      handle_pause_or_continue(state, wait_blocks, ask_blocks, sync_results, log_calls?)
    end
  end

  # Send one tool call to the worker that serves it, with the settings of
  # its pack and stand-ins for the credentials it may use.
  #
  # Where the pack matters (the policy allows by pack, or configures one),
  # the task names the pack it was allowed by and configured for, and the
  # registry hands it only to a worker serving the tool under that pack. A
  # worker that comes back with the tool in another pack gets nothing: the
  # call fails closed, its key kept on the call and its result.
  defp dispatch_worker_call(state, offered, tc, idempotency_key) do
    policy = state.subagent_def.tool_policy

    known = call_pack(state, offered, tc)
    pack = if known == :unknown, do: nil, else: known
    settings = ToolPolicy.settings_for(policy, pack)

    expect_pack =
      if (ToolPolicy.uses_packs?(policy) or policy.settings != %{}) and known != :unknown,
        do: {:pack, pack}

    credentials =
      Norns.Credentials.stand_ins(
        state.account_id,
        subagent_agent(state),
        state.subagent_def.tool_policy.credentials,
        %{
          run_id: state.run.id,
          task_id: tc["id"],
          caller: state.run.caller,
          owners: state.subagent_def.caller_policy.owners,
          settings: settings
        }
      )

    {:ok, task_id} =
      WorkerRegistry.dispatch_task(state.account_id, tc["name"], tc["arguments"],
        from_pid: self(),
        subagent_id: state.subagent_id,
        run_id: state.run.id,
        caller: state.run.caller,
        credentials: credentials,
        settings: settings,
        gard: tool_gard(offered, tc, state),
        agent: subagent_agent(state),
        idempotency_key: idempotency_key,
        expect_pack: expect_pack
      )

    task_id
  end

  # Personal sign-ins before dispatch. A tool that declares the credentials
  # it uses (`credentials: ["gmail"]`) is checked against the OAuth ones among
  # them (`Norns.Credentials` rows with an `oauth_provider` that this
  # subagent names): when the person the run acts for has not signed in,
  # the call is not sent, since the gateway could only refuse it. Instead it
  # becomes the run's question, with a sign-in link (the first such call
  # only, and not beside an ask_human: one question at a time). Any other
  # such call, and a call with no person behind it or no app set up, gets an
  # error result the model can act on. The token itself reaches the tool
  # only through the gateway, as for any credential.
  defp declared_credentials(state, offered, block) do
    case destination_tool(state, offered, block) do
      nil -> []
      tool -> Map.get(tool, :credentials) || []
    end
  end

  defp resolve_sign_ins(state, blocks, offered, ask_blocks, log_calls?) do
    declared = Map.new(blocks, &{&1["id"], declared_credentials(state, offered, &1)})
    named = state.subagent_def.tool_policy.credentials || []

    if Enum.all?(blocks, &((Map.get(declared, &1["id"], []) -- (Map.get(declared, &1["id"], []) -- named)) == [])) do
      {blocks, [], ask_blocks}
    else
      agent_id = subagent_agent(state)
      person = Norns.OAuth.person_for(state.run.caller, state.subagent_def.caller_policy.owners)
      providers = oauth_providers(state.account_id, agent_id, named)

      {ready, results, asks} =
        Enum.reduce(blocks, {[], [], ask_blocks}, fn block, {ready, results, asks} ->
          wanted = (declared[block["id"]] || []) |> Enum.map(&providers[&1]) |> Enum.reject(&is_nil/1)

          case sign_in_state(wanted, state.account_id, agent_id, person) do
            :ok ->
              {[block | ready], results, asks}

            {:sign_in, provider} ->
              link = Norns.OAuth.sign_in_link(state.account_id, agent_id, provider, person, state.run.id)
              label = Norns.OAuth.label(provider)

              if asks == [] do
                question = "To do that I need access to your #{label} account.\nConnect #{label}: #{link}"
                {ready, results, [Map.merge(block, %{"credential" => provider.name, "credential_question" => question})]}
              else
                content = "#{label} isn't connected for #{person["name"] || person["id"]}. Give them this link, labeled \"Connect #{label}\", and call #{block["name"]} again once they have: #{link}"
                {ready, [credential_error(state, block, "credential_missing", provider.name, content, log_calls?) | results], asks}
              end

            {:error, reason, name} ->
              content = Norns.OAuth.explain(reason, name)
              {ready, [credential_error(state, block, "credential_unavailable", name, content, log_calls?) | results], asks}
          end
        end)

      {Enum.reverse(ready), Enum.reverse(results), asks}
    end
  end

  # Credential name => OAuth app name, for the OAuth credentials among `names`
  # this Agent may use.
  defp oauth_providers(account_id, agent_id, names) do
    account_id
    |> Norns.Credentials.list_credentials()
    |> Enum.filter(&(&1.name in names and &1.oauth_provider != nil and Norns.Credentials.usable_by?(&1, agent_id)))
    |> Map.new(&{&1.name, &1.oauth_provider})
  end

  defp sign_in_state([], _account_id, _agent_id, _person), do: :ok
  defp sign_in_state([name | _], _account_id, _agent_id, nil), do: {:error, :needs_person, name}

  defp sign_in_state(names, account_id, agent_id, person) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case Norns.OAuth.provider_for(account_id, agent_id, name) do
        nil ->
          {:halt, {:error, :no_provider, name}}

        provider ->
          if Norns.OAuth.connected?(agent_id, provider, person["id"]),
            do: {:cont, :ok},
            else: {:halt, {:sign_in, provider}}
      end
    end)
  end

  defp credential_error(state, block, kind, name, content, log_calls?) do
    if log_calls? do
      append(state.run, Events.tool_call(%{
        "tool_call_id" => block["id"],
        "name" => block["name"],
        "arguments" => block["arguments"] || %{},
        "step" => state.step
      }))
    end

    make_system_result(state, block, block["name"], kind, %{"credential" => name}, content, true)
  end

  defp split_conflicted(_state, []), do: {[], []}

  defp split_conflicted(state, blocks) do
    case WorkerRegistry.conflicting_tools(state.account_id, gard: state.gard_id, agent: subagent_agent(state)) do
      [] -> {[], blocks}
      names -> Enum.split_with(blocks, &(&1["name"] in names))
    end
  end

  defp resolve_conflicted_tools(state, blocks, log_calls?) do
    Enum.map(blocks, fn block ->
      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => block["name"],
          "arguments" => block["arguments"] || %{},
          "step" => state.step
        }))
      end

      append(state.run, Events.build("tool_call_denied", %{
        "requesting_agent_id" => state.subagent_id,
        "requesting_agent_name" => (state.subagent && state.subagent.name) || "",
        "mode" => "conflict",
        "policy" => "tools",
        "tool_name" => block["name"],
        "reason" => "definition_conflict",
        "step" => state.step
      }))

      make_system_result(state, block, block["name"], "tool_denied",
        %{"tool_name" => block["name"], "reason" => "definition_conflict"}, "", true)
    end)
  end

  # A denied tool call gets an error result back to the LLM (recoverable — it
  # can pick an allowed tool) and a tool_call_denied audit event, mirroring
  # the child decision trail.
  defp resolve_denied_tools(state, blocks, log_calls?, packs) do

    Enum.map(blocks, fn block ->
      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => block["name"],
          "arguments" => block["arguments"] || %{},
          "step" => state.step
        }))
      end

      {:error, policy, reason} = Policy.authorize(state.subagent_def, block["name"], call_policy_ctx(state, packs, block))

      # `mode` is the allowlist's for an allowlist refusal, "caller" for a
      # caller rule's, so older readers of the event still make sense of it.
      mode = if policy == "tools", do: to_string(state.subagent_def.tool_policy.mode), else: policy

      append(state.run, Events.build("tool_call_denied", %{
        "requesting_agent_id" => state.subagent_id,
        "requesting_agent_name" => (state.subagent && state.subagent.name) || "",
        "mode" => mode,
        "policy" => policy,
        "tool_name" => block["name"],
        "reason" => reason,
        "step" => state.step
      }))

      make_system_result(state, block, block["name"], "tool_denied", %{"tool_name" => block["name"]}, "", true)
    end)
  end

  # The pack a worker put the offered tool `name` in, or nil.
  defp tool_pack(offered, name) do
    Enum.find_value(offered, fn tool -> if tool.name == name, do: Map.get(tool, :pack) end)
  end

  defp policy_ctx(state, packs, name), do: %{caller: state.run && state.run.caller, pack: packs[name]}

  # Name => pack of the tools this subagent could be offered, policy aside;
  # empty when its policy names no pack, so the common case looks nothing up.
  # The pack comes from the worker serving the tool now, the same list the
  # offer was built from.
  defp tool_packs(state) do
    if ToolPolicy.uses_packs?(state.subagent_def.tool_policy) do
      state.account_id
      |> Catalog.for_account(extra: state.subagent_def.tools, gard: state.gard_id, agent: subagent_agent(state))
      |> Map.new(&{&1.name, Map.get(&1, :pack)})
    else
      %{}
    end
  end

  # The policy context of one call. A call resumed from the log is judged by
  # the tool at its recorded destination (`call_pack/3`), not whatever the
  # catalog offers under its name.
  defp call_policy_ctx(state, packs, block) do
    %{caller: state.run && state.run.caller, pack: if(Map.has_key?(block, "dispatch_gard") and packs != %{}, do: call_pack(state, [], block), else: packs[block["name"]])}
  end

  # The tool a call is sent to. A call resumed from the log goes to the gard
  # its first dispatch recorded (`tool_gard/3`), so it is that gard's
  # worker's tool, which a same-named tool elsewhere can shadow in the
  # offer: the gard's tool shadows the account-wide one, and a resumed
  # process's def lists the account-wide ones first. nil while that worker
  # is not back. Any other call goes to the tool on offer.
  defp destination_tool(state, _offered, %{"dispatch_gard" => gard, "name" => name}) do
    state.account_id
    |> WorkerRegistry.available_tools(gard: gard, agent: subagent_agent(state))
    |> Enum.find(&(&1.name == name and &1.gard == gard))
  end

  defp destination_tool(_state, offered, tc), do: Enum.find(offered, &(&1.name == tc["name"]))

  # The pack a call is allowed by and configured for: its destination
  # tool's, or, while that worker is not back, the one its first dispatch
  # recorded (`dispatch_pack`, see Replay), under the policy as it stands
  # now. `:unknown` when neither says.
  defp call_pack(state, offered, tc) do
    case destination_tool(state, offered, tc) do
      nil -> if Map.has_key?(tc, "dispatch_pack"), do: tc["dispatch_pack"], else: :unknown
      tool -> Map.get(tool, :pack)
    end
  end

  defp resolve_list_subagents(state, blocks, log_calls?) do
    Enum.map(blocks, fn block ->
      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => "list_agents",
          "arguments" => block["arguments"] || %{},
          "step" => state.step
        }))
      end

      policy = state.subagent_def.subagents

      case SubagentPolicy.authorize_list(policy) do
        {:error, reason} ->
          append_subagent_decision(state, "subagent_list_denied", policy, nil, reason)

          make_system_result(state, block, "list_agents", "subagent_list_denied", %{}, "", true)

        :ok ->
          append_subagent_decision(state, "subagent_list_allowed", policy, nil, nil)

          subagents =
            state.account_id
            |> Subagents.list_subagents(agent_scope(state))
            |> Enum.reject(&(&1.id == state.subagent_id))
            |> Enum.map(fn a -> %{"name" => a.name, "purpose" => a.purpose || ""} end)

          make_system_result(state, block, "list_agents", "list_agents", %{"agents" => subagents}, "", false)
      end
    end)
  end

  # Reads of the account's runs. Errors (denied, unknown run or subagent) go back
  # to the model as recoverable tool errors. A policy denial is also audited
  # as `subagent_inspect_denied`; allowed reads are not, since the tool_call
  # event already records them.
  defp resolve_inspect_runs(state, blocks, log_calls?) do
    Enum.map(blocks, fn block ->
      name = block["name"]
      args = block["arguments"] || %{}

      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => name,
          "arguments" => args,
          "step" => state.step
        }))
      end

      policy = state.subagent_def.subagents

      result =
        with :ok <- authorize_inspect(state, policy, name) do
          case name do
            "inspect_run" ->
              Introspection.inspect_run(state.account_id, args["run_id"], agent_scope(state))

            "history_describe" ->
              Norns.History.describe(state.account_id, agent_scope(state))

            "history_search" ->
              Norns.History.search(state.account_id, args, agent_scope(state))

            "history_query" ->
              Norns.History.Query.run(state.account_id, args, agent_scope(state))
          end
        end

      case result do
        {:ok, data} ->
          # Round-trip so the live result matches what replay reads back from
          # the log: string keys, timestamps as ISO strings.
          data = data |> Jason.encode!() |> Jason.decode!()
          make_system_result(state, block, name, name, data, "", false)

        {:error, reason} ->
          make_system_result(state, block, name, "#{name}_error", %{"error" => reason}, "", true)
      end
    end)
  end

  # The subagent's own schedules (`Norns.Schedules`). A `schedule` call
  # re-run after a crash finds the trigger it made by run and call id, so
  # recovery never makes a second one.
  defp resolve_schedules(state, blocks, log_calls?) do
    Enum.map(blocks, fn block ->
      name = block["name"]
      args = block["arguments"] || %{}

      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => name,
          "arguments" => args,
          "step" => state.step
        }))
      end

      subagent = state.subagent || Subagents.get_subagent!(state.subagent_id)

      result =
        case name do
          "schedule" ->
            Norns.Schedules.create(
              %{
                account_id: state.account_id,
                subagent: subagent,
                run: state.run,
                conversation_key: state.conversation_key,
                tool_call_id: block["id"]
              },
              args
            )

          "list_schedules" ->
            Norns.Schedules.list(state.account_id, subagent.id)

          "cancel_schedule" ->
            Norns.Schedules.cancel(state.account_id, subagent.id, args["schedule_id"])
        end

      case result do
        {:ok, data} ->
          data = data |> Jason.encode!() |> Jason.decode!()
          make_system_result(state, block, name, name, data, "", false)

        {:error, reason} ->
          make_system_result(state, block, name, "#{name}_error", %{"error" => reason}, "", true)
      end
    end)
  end

  # publish (Norns.Events): an event from this subagent's Agent. Recorded
  # with the run and call id, so a call re-run after a crash publishes once.
  defp resolve_publish(state, blocks, log_calls?) do
    Enum.map(blocks, fn block ->
      name = block["name"]
      args = block["arguments"] || %{}

      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => name,
          "arguments" => args,
          "step" => state.step
        }))
      end

      subagent = state.subagent || Subagents.get_subagent!(state.subagent_id)

      result =
        case Norns.Agents.get_agent(state.account_id, subagent.agent_id) do
          nil -> {:error, "this subagent has no Agent to publish as"}
          agent -> Norns.Events.tool_publish(agent, state.run && state.run.id, block["id"], args)
        end

      case result do
        {:ok, data} -> make_system_result(state, block, name, name, data, "", false)
        {:error, reason} -> make_system_result(state, block, name, "#{name}_error", %{"error" => reason}, "", true)
      end
    end)
  end

  # The subagent's goal (Norns.Goals). Writes are recorded with the run and
  # tool call id, so a call re-run after a crash finds them and changes
  # nothing twice.
  defp resolve_goals(state, blocks, log_calls?) do
    goal = if blocks != [], do: Norns.Goals.active_goal(state.subagent_id)

    Enum.map(blocks, fn block ->
      name = block["name"]
      args = block["arguments"] || %{}

      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => name,
          "arguments" => args,
          "step" => state.step
        }))
      end

      ctx = %{run: state.run, tool_call_id: block["id"]}

      result =
        case {name, goal} do
          {"milestone_verdict", _} -> Norns.Goals.tool_verdict(ctx, state.subagent_id, args)
          {_, nil} -> {:error, "you have no active goal"}
          {"goal_read", goal} -> Norns.Goals.tool_read(goal)
          {"goal_update", goal} -> Norns.Goals.tool_update(ctx, goal, args)
          {"milestone_complete", goal} -> Norns.Goals.tool_complete_milestone(ctx, goal, args)
        end

      case result do
        {:ok, data} ->
          data = data |> Jason.encode!() |> Jason.decode!()
          make_system_result(state, block, name, name, data, "", false)

        {:error, reason} ->
          make_system_result(state, block, name, "#{name}_error", %{"error" => reason}, "", true)
      end
    end)
  end

  # find_tools (Norns.Tools.OnDemand): what it loads is in its result,
  # which the next step reads back out of the history.
  defp resolve_find_tools(state, blocks, log_calls?) do
    Enum.map(blocks, fn block ->
      args = block["arguments"] || %{}

      if log_calls? do
        append(state.run, Events.tool_call(%{
          "tool_call_id" => block["id"],
          "name" => OnDemand.name(),
          "arguments" => args,
          "step" => state.step
        }))
      end

      allowed =
        Catalog.for_account(state.account_id,
          extra: state.subagent_def.tools,
          policy: state.subagent_def.tool_policy,
          gard: state.gard_id,
          agent: subagent_agent(state)
        )
        |> then(&Policy.filter_for_caller(state.subagent_def, state.run.caller, &1))

      case OnDemand.find(allowed, args) do
        {:ok, data} ->
          make_system_result(state, block, OnDemand.name(), OnDemand.name(), data, OnDemand.content(data), false)

        {:error, reason} ->
          make_system_result(state, block, OnDemand.name(), "find_tools_error", %{"error" => reason}, reason, true)
      end
    end)
  end

  defp authorize_inspect(state, policy, tool_name) do
    with {:error, reason} = denied <- SubagentPolicy.authorize_inspect(policy) do
      append(state.run, Events.build("subagent_inspect_denied", %{
        "requesting_agent_id" => state.subagent_id,
        "requesting_agent_name" => (state.subagent && state.subagent.name) || "",
        "mode" => to_string(policy.mode),
        "tool_name" => tool_name,
        "reason" => reason,
        "step" => state.step
      }))

      denied
    end
  end

  # The agent whose workers serve this subagent's runs.
  defp subagent_agent(%{subagent: %{agent_id: agent_id}}), do: agent_id
  defp subagent_agent(_state), do: nil

  # What a subagent may see of other subagents and runs: its own agent.
  defp agent_scope(%{subagent: %{agent_id: agent_id}}) when not is_nil(agent_id), do: [agent_id]
  defp agent_scope(%{subagent_id: subagent_id}), do: [Subagents.get_subagent!(subagent_id).agent_id]

  # Audit trail for every child permission decision, allowed or denied.
  defp append_subagent_decision(state, event_type, policy, target_name, reason) do
    payload = %{
      "requesting_agent_id" => state.subagent_id,
      "requesting_agent_name" => (state.subagent && state.subagent.name) || "",
      "mode" => to_string(policy.mode),
      "step" => state.step
    }

    payload = if target_name, do: Map.put(payload, "target_agent_name", target_name), else: payload
    payload = if reason, do: Map.put(payload, "reason", reason), else: payload

    append(state.run, Events.build(event_type, payload))
  end

  defp resolve_launch_subagents(state, blocks, log_calls?) do
    Enum.reduce(blocks, {[], [], state}, fn block, acc ->
      case block["child_run_id"] do
        nil -> launch_child(block, log_calls?, acc)
        child_run_id -> reattach_subagent(block, child_run_id, acc)
      end
    end)
  end

  # Replay tagged this call with the run it already started, so the child exists
  # and may well have finished. Relaunching would pay for its work a second time
  # and orphan the run the parent's own event log points at.
  defp reattach_subagent(block, child_run_id, {results, pending, st}) do
    case {Runs.get_run(child_run_id), async_launch?(block)} do
      {%Runs.Run{} = child_run, true} ->
        name = get_in(block, ["arguments", "agent_name"]) || ""
        {results ++ [launch_started_result(st, block, name, child_run.id)], pending, st}

      {child_run, _} ->
        reattach_subagent_run(block, child_run_id, child_run, {results, pending, st})
    end
  end

  defp reattach_subagent_run(block, child_run_id, child_run, {results, pending, st}) do
    case child_run do
      nil ->
        result = make_system_result(st, block, launch_tool(block), "subagent_missing", %{"run_id" => child_run_id}, "", true)
        {results ++ [result], pending, st}

      child_run ->
        # Subscribe before reading the status: if the child finishes in the gap
        # the broadcast still reaches us, and if it finished earlier the row
        # tells us. Both firing is harmless — the second finds no pending entry.
        Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{child_run.subagent_id}")
        reattach_to_status(block, Runs.get_run!(child_run_id), {results, pending, st})
    end
  end

  defp reattach_to_status(block, %{status: status} = child_run, {results, pending, st}) when status in ["completed", "failed"] do
    {ok_or_error, {:kind, kind, data, content}} = child_result(pending_entry(block), child_run, status)
    {results ++ [make_system_result(st, block, launch_tool(block), kind, data, content, ok_or_error == :error)], pending, st}
  end

  defp reattach_to_status(block, child_run, {results, pending, st}) do
    entry = pending_entry(block)

    if entry.ask && deadline_passed?(entry.ask) do
      # The deadline passed while this process was down.
      {:ok, {:kind, kind, data, content}} = ask_timed_out(entry.ask, child_run.id)
      cancel_asked_run(child_run.id)
      {results ++ [make_system_result(st, block, "ask_agent", kind, data, content, false)], pending, st}
    else
      ensure_child_running(child_run)
      task_id = "subagent_#{block["id"]}"
      entry = %{entry | task_id: task_id, run_id: child_run.id, tool_call_id: block["id"]}
      st = put_in(st.pending_subagents[child_run.id], arm_ask_deadline(entry))
      {results, pending ++ [{task_id, {:subagent, block}}], st}
    end
  end

  defp launch_tool(%{"name" => "ask_agent"}), do: "ask_agent"
  defp launch_tool(_block), do: "launch_agent"

  # `launch_agent` with `wait: false`: the lead goes on (or ends its run) and
  # hears back from the child as a message in this conversation.
  defp async_launch?(block), do: get_in(block, ["arguments", "wait"]) in [false, "false"]

  defp launch_started_result(st, block, name, child_run_id) do
    content =
      "Started #{name} as run #{child_run_id}. You are not waiting on it: its result will arrive in this " <>
        "conversation as a new message when it finishes."

    make_system_result(st, block, "launch_agent", "subagent_started", %{"agent_name" => name, "run_id" => child_run_id}, content, false)
  end

  # What a parked parent keeps per child run. `ask` is set for an ask_agent
  # call: who was asked, at which door, and the deadline.
  defp pending_entry(%{"name" => "ask_agent"} = block) do
    args = block["arguments"] || %{}
    ask = block["ask"] || %{}

    %{
      task_id: nil,
      run_id: nil,
      tool_call_id: block["id"],
      ask: %{
        agent: ask["agent"] || args["agent"],
        door: ask["door"] || args["door"],
        deadline_at: parse_deadline(block["deadline_at"]),
        timer: nil
      }
    }
  end

  defp pending_entry(block), do: %{task_id: nil, run_id: nil, tool_call_id: block["id"], ask: nil}

  # A partial crash can leave the parent resumed and the child not. Nothing else
  # will restart it, so the parent would wait out the task timeout for a result
  # no process is going to produce. It goes through `Registry.resume_subagent/4`
  # and its gate: a child that boot left alone (paused, archived, or one of
  # two active runs) stays alone, and the parent waits on it.
  defp ensure_child_running(child_run) do
    conversation_key = (child_run.conversation && child_run.conversation.key) || "default"

    if Norns.Subagents.Registry.alive?(child_run.account_id, child_run.subagent_id, conversation_key) do
      :ok
    else
      case Norns.Subagents.Registry.resume_subagent(child_run.id, child_run.subagent_id, child_run.account_id,
             conversation_key: conversation_key
           ) do
        {:ok, _pid} ->
          :ok

        {:error, {:already_started, _pid}} ->
          :ok

        {:error, reason} ->
          Logger.warning("Run #{child_run.id}: not bringing the child back (#{inspect(reason)}); the parent waits on it")
          {:error, reason}
      end
    end
  end

  defp launch_child(block, log_calls?, {results, pending, st}) do
    if log_calls? do
      append(st.run, Events.tool_call(%{
        "tool_call_id" => block["id"],
        "name" => "launch_agent",
        "arguments" => block["arguments"] || %{},
        "step" => st.step
      }))
    end

    subagent_name = get_in(block, ["arguments", "agent_name"]) || ""
    message = get_in(block, ["arguments", "message"]) || ""
    context = get_in(block, ["arguments", "context"])

    # Lookup is scoped to this subagent's account and agent, so a target in
    # another account or agent reads as not found.
    child_subagent = Subagents.get_subagent_by_name(st.account_id, subagent_name, agent_scope(st))
    policy = st.subagent_def.subagents
    authorization = SubagentPolicy.authorize_launch(policy, subagent_name)

    # Absolute depth from the root run, not distance from this subagent.
    child_depth = (st.run && st.run.depth && st.run.depth + 1) || 1
    depth_authorization = SubagentPolicy.authorize_depth(policy, child_depth)

    cond do
      match?({:error, _}, authorization) ->
        {:error, reason} = authorization
        append_subagent_decision(st, "subagent_launch_denied", policy, subagent_name, reason)

        data = %{"agent_name" => subagent_name, "reason" => reason}
        result = make_system_result(st, block, "launch_agent", "subagent_denied", data, "", true)
        {results ++ [result], pending, st}

      match?({:error, _}, depth_authorization) ->
        append_subagent_decision(st, "subagent_launch_denied", policy, subagent_name, "max_depth")

        data = %{"agent_name" => subagent_name, "reason" => "max_depth", "max_depth" => policy.max_depth}
        result = make_system_result(st, block, "launch_agent", "subagent_denied", data, "", true)
        {results ++ [result], pending, st}

      is_nil(child_subagent) ->
        data = %{"agent_name" => subagent_name}
        result = make_system_result(st, block, "launch_agent", "subagent_not_found", data, "", true)
        {results ++ [result], pending, st}

      child_subagent.id == st.subagent_id ->
        data = %{"agent_name" => subagent_name}
        result = make_system_result(st, block, "launch_agent", "subagent_self", data, "", true)
        {results ++ [result], pending, st}

      true ->
        append_subagent_decision(st, "subagent_launch_allowed", policy, subagent_name, nil)

        # Subscribe to child subagent events
        Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{child_subagent.id}")

        # The child decides whether it is launched fresh or into the one
        # conversation it keeps for this parent conversation.
        conversation_key =
          SubagentConversation.key(
            SubagentDef.from_subagent(child_subagent).subagent_conversation,
            block["id"],
            st.run && st.run.conversation_id
          )

        # A child working on the same task should see the same filesystem —
        # inherit the parent's gard unless the call names a different one.
        child_gard = get_in(block, ["arguments", "gard_id"]) || st.gard_id

        origin = %{"kind" => "launch", "run_id" => st.run && st.run.id}
        origin = if async_launch?(block), do: Map.put(origin, "notify", true), else: origin

        spawn_opts = [
          conversation_key: conversation_key,
          parent_run_id: st.run && st.run.id,
          depth: child_depth,
          gard_id: child_gard,
          origin: origin
        ]

        spawn_opts = if context, do: Keyword.put(spawn_opts, :context, context), else: spawn_opts

        case Norns.Subagents.Registry.send_message(st.account_id, child_subagent.id, message, spawn_opts) do
          {:ok, child_run_id} ->
            task_id = "subagent_#{block["id"]}"

            launched_payload = %{
              "tool_call_id" => block["id"],
              "child_agent_name" => subagent_name,
              "child_run_id" => to_string(child_run_id),
              "step" => st.step
            }

            launched_payload =
              if context, do: Map.put(launched_payload, "context", context), else: launched_payload

            append(st.run, Events.subagent_launched(launched_payload))

            broadcast(st, :tool_call, %{name: "launch_agent", arguments: block["arguments"]})

            if async_launch?(block) do
              # Not waited on: the call answers now, and the child's result
              # arrives later as a message in this conversation (ChildNotice).
              {results ++ [launch_started_result(st, block, subagent_name, child_run_id)], pending, st}
            else
              # Synthetic tool_call block for pending task tracking
              synthetic_tc = %{
                "id" => block["id"],
                "name" => "launch_agent",
                "arguments" => block["arguments"]
              }

              st =
                put_in(st.pending_subagents[child_run_id], %{
                  task_id: task_id,
                  run_id: child_run_id,
                  tool_call_id: block["id"],
                  ask: nil
                })

              {results, pending ++ [{task_id, {:subagent, synthetic_tc}}], st}
            end

          # A per_parent child still working on the last assignment, or parked
          # on a question to the user. Refused rather than queued: the model
          # can wait for the earlier launch, and a second writer on the same
          # conversation is what the setting exists to rule out.
          {:error, :busy} ->
            data = %{"agent_name" => subagent_name}
            result = make_system_result(st, block, "launch_agent", "subagent_busy", data, "", true)
            {results ++ [result], pending, st}

          {:error, reason} ->
            data = %{"agent_name" => subagent_name, "reason" => inspect(reason)}
            result = make_system_result(st, block, "launch_agent", "subagent_launch_failed", data, "", true)
            {results ++ [result], pending, st}
        end
    end
  end

  # -- ask_agent ---------------------------------------------------------------
  #
  # launch_agent across Agents. The target is another Agent of the account,
  # at one of its declared doors, and only through a grant
  # (`Norns.Agents.Grants`). The child run starts on the door's subagent in
  # a conversation of its own; its caller is this subagent (kind `agent`,
  # via `ask`), acting for whoever this run acts for. The parent parks like
  # a launch, with a deadline: a door may wait hours on its own human.

  @default_ask_minutes 240
  @max_ask_minutes 7 * 24 * 60

  defp resolve_ask_agents(state, blocks, log_calls?) do
    Enum.reduce(blocks, {[], [], state}, fn block, acc ->
      case block["child_run_id"] do
        nil -> ask_child(block, log_calls?, acc)
        child_run_id -> reattach_subagent(block, child_run_id, acc)
      end
    end)
  end

  defp ask_child(block, log_calls?, {results, pending, st}) do
    if log_calls? do
      append(st.run, Events.tool_call(%{
        "tool_call_id" => block["id"],
        "name" => "ask_agent",
        "arguments" => block["arguments"] || %{},
        "step" => st.step
      }))
    end

    args = block["arguments"] || %{}
    slug = blank_to_nil(args["agent"])
    door = blank_to_nil(args["door"])
    message = args["message"] || ""
    data = %{"agent" => slug, "door" => door}

    from_agent = subagent_agent(st) && Norns.Agents.get_agent(st.account_id, subagent_agent(st))
    child_depth = (st.run && st.run.depth && st.run.depth + 1) || 1
    policy = st.subagent_def.subagents

    resolution =
      cond do
        is_nil(from_agent) -> {:error, :no_grant}
        match?({:error, _}, SubagentPolicy.authorize_depth(policy, child_depth)) -> {:error, :max_depth}
        true -> Norns.Agents.Grants.resolve(st.account_id, from_agent.id, slug, door)
      end

    case resolution do
      {:ok, target} ->
        start_ask(block, target, from_agent, message, child_depth, {results, pending, st})

      {:error, :no_grant} ->
        append_ask_denied(st, slug, door, "no_grant")
        {results ++ [make_system_result(st, block, "ask_agent", "ask_no_grant", data, "", true)], pending, st}

      {:error, {:door_required, doors}} ->
        data = Map.put(data, "doors", doors)
        {results ++ [make_system_result(st, block, "ask_agent", "ask_door_required", data, "", true)], pending, st}

      {:error, :max_depth} ->
        append_ask_denied(st, slug, door, "max_depth")
        data = Map.merge(data, %{"reason" => "max_depth", "max_depth" => policy.max_depth})
        {results ++ [make_system_result(st, block, "ask_agent", "ask_failed", data, "", true)], pending, st}
    end
  end

  defp start_ask(block, target, from_agent, message, child_depth, {results, pending, st}) do
    %{agent: to, door: door, subagent: door_subagent} = target
    data = %{"agent" => to.slug, "door" => door}

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{door_subagent.id}")

    spawn_opts = [
      conversation_key: "ask:#{st.run.id}:#{block["id"]}",
      parent_run_id: st.run.id,
      depth: child_depth,
      origin: %{"kind" => "ask", "run_id" => st.run.id, "agent" => from_agent.slug, "door" => door}
    ]

    case Norns.Subagents.Registry.send_message(st.account_id, door_subagent.id, message, spawn_opts) do
      {:ok, child_run_id} ->
        deadline_at = DateTime.add(DateTime.utc_now(), ask_minutes(block) * 60, :second)

        append(st.run, Events.subagent_launched(%{
          "tool_call_id" => block["id"],
          "tool" => "ask_agent",
          "child_agent_name" => door_subagent.name,
          "child_run_id" => to_string(child_run_id),
          "agent" => to.slug,
          "door" => door,
          "deadline_at" => DateTime.to_iso8601(deadline_at),
          "step" => st.step
        }))

        broadcast(st, :tool_call, %{name: "ask_agent", arguments: block["arguments"]})

        task_id = "subagent_#{block["id"]}"
        synthetic_tc = %{"id" => block["id"], "name" => "ask_agent", "arguments" => block["arguments"]}

        entry = %{
          task_id: task_id,
          run_id: child_run_id,
          tool_call_id: block["id"],
          ask: %{agent: to.slug, door: door, deadline_at: deadline_at, timer: nil}
        }

        st = put_in(st.pending_subagents[child_run_id], arm_ask_deadline(entry))
        {results, pending ++ [{task_id, {:subagent, synthetic_tc}}], st}

      {:error, :agent_paused} ->
        data = Map.put(data, "reason", "agent_paused")
        {results ++ [make_system_result(st, block, "ask_agent", "ask_failed", data, "", true)], pending, st}

      {:error, reason} ->
        data = Map.put(data, "reason", inspect(reason))
        {results ++ [make_system_result(st, block, "ask_agent", "ask_failed", data, "", true)], pending, st}
    end
  end

  defp ask_minutes(block) do
    case get_in(block, ["arguments", "deadline_minutes"]) do
      n when is_integer(n) and n > 0 -> min(n, @max_ask_minutes)
      _ -> @default_ask_minutes
    end
  end

  defp append_ask_denied(st, slug, door, reason) do
    payload =
      %{
        "requesting_agent_id" => st.subagent_id,
        "requesting_agent_name" => (st.subagent && st.subagent.name) || "",
        "target_agent" => slug,
        "door" => door,
        "reason" => reason,
        "step" => st.step
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    append(st.run, Events.build("ask_agent_denied", payload))
  end

  defp arm_ask_deadline(%{ask: %{deadline_at: %DateTime{} = at} = ask, run_id: run_id} = entry) do
    ms = max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0)
    %{entry | ask: %{ask | timer: Process.send_after(self(), {:ask_deadline, run_id}, ms)}}
  end

  defp arm_ask_deadline(entry), do: entry

  defp deadline_passed?(%{deadline_at: %DateTime{} = at}), do: DateTime.compare(at, DateTime.utc_now()) != :gt
  defp deadline_passed?(_ask), do: false

  defp parse_deadline(%DateTime{} = at), do: at

  defp parse_deadline(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp parse_deadline(_), do: nil

  defp ask_data(ask, run_id), do: %{"run_id" => run_id, "agent" => ask.agent, "door" => ask.door}

  defp ask_timed_out(ask, run_id), do: {:ok, {:kind, "ask_timed_out", ask_data(ask, run_id), ""}}

  # Nobody waits for the answer any more; stop the door's run so it doesn't
  # keep working (or keep its human waiting) for nothing.
  defp cancel_asked_run(run_id) do
    case Runs.get_run(run_id) do
      nil -> :ok
      run -> Norns.Runs.Cancel.cancel(run)
    end
  end

  # The tool result for a child run that ended. A launch reports completed /
  # failed; an ask reports answered, declined (the door's run was cancelled:
  # its owner or worker said no) or failed.
  defp child_result(%{ask: nil}, child_run, "completed") do
    {:ok, {:kind, "subagent_completed", %{"run_id" => child_run.id, "status" => "completed"}, child_run.output || ""}}
  end

  defp child_result(%{ask: nil}, child_run, "failed") do
    error = get_in(child_run.failure_metadata, ["error"]) || "sub-agent run failed"
    {:error, {:kind, "subagent_failed", %{"run_id" => child_run.id, "status" => "failed"}, error}}
  end

  defp child_result(%{ask: ask}, child_run, "completed") do
    {:ok, {:kind, "ask_answered", ask_data(ask, child_run.id), child_run.output || ""}}
  end

  defp child_result(%{ask: ask}, child_run, "failed") do
    if get_in(child_run.failure_metadata, ["error_code"]) == "cancelled" do
      {:ok, {:kind, "ask_declined", ask_data(ask, child_run.id), ""}}
    else
      error = get_in(child_run.failure_metadata, ["error"]) || "the asked agent's run failed"
      {:error, {:kind, "ask_failed", ask_data(ask, child_run.id), error}}
    end
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  # A tool result the orchestrator resolves itself. Core writes no prose for
  # the model: the message carries a `kind` and envelope `data`, and the LLM
  # worker renders it (Format.render_message/1). Account content on such a
  # result — a child's output, an error a worker raised — stays in `content`.
  # -- Code mode (Norns.Tools.Code) --------------------------------------
  #
  # A program runs on a code worker and stops at each call to a tool. Core
  # runs those calls like any other, logged with `parent_tool_call_id`, and
  # sends the program back with the journal of calls so far; the worker
  # replays it to the next stop. The model sees only run_code's final result.

  # The tools a program may call: what the subagent is offered this run,
  # less built-ins and run_code itself.
  defp code_functions(state) do
    Catalog.for_account(state.account_id,
      extra: state.subagent_def.tools,
      policy: state.subagent_def.tool_policy,
      gard: state.gard_id,
      agent: subagent_agent(state)
    )
    |> then(&Policy.filter_for_caller(state.subagent_def, state.run.caller, &1))
    |> CodeMode.callable()
  end

  # Send the program, with the calls it has made that have results, to a
  # code worker. The journal is read from the log so a resumed run sends
  # what a live one would.
  defp dispatch_code(state, offered, tc) do
    journal =
      state.run.id
      |> Runs.code_journal(tc["id"])
      |> Enum.filter(&Map.has_key?(&1, "result"))
      |> Enum.map(&Map.take(&1, ["seq", "name", "arguments", "result", "is_error"]))

    input = CodeMode.task_input(tc["arguments"], code_functions(state), journal)

    {:ok, task_id} =
      WorkerRegistry.dispatch_task(state.account_id, CodeMode.name(), input,
        from_pid: self(),
        subagent_id: state.subagent_id,
        run_id: state.run.id,
        caller: state.run.caller,
        gard: tool_gard(offered, tc, state),
        agent: subagent_agent(state)
      )

    task_id
  end

  defp diverged?(call, recorded) do
    case Map.fetch(recorded, call["seq"]) do
      {:ok, first} ->
        arguments = if is_map(call["arguments"]), do: call["arguments"], else: %{}
        to_string(call["name"]) != first["name"] or arguments != first["arguments"]

      :error ->
        false
    end
  end

  defp code_paused(state, pending, task_id, tc, calls, remaining_tasks) do
    journal = Runs.code_journal(state.run.id, tc["id"])
    answered = MapSet.new(for(e <- journal, Map.has_key?(e, "result"), do: e["seq"]))
    logged = MapSet.new(journal, & &1["seq"])
    recorded = Map.new(journal, &{&1["seq"], &1})

    calls =
      calls
      |> Enum.filter(&(is_map(&1) and is_integer(&1["seq"]) and &1["seq"] > 0))
      |> Enum.uniq_by(& &1["seq"])

    # A seq names one call for good: its key, its gard and its result are
    # that call's. A program that now makes a different call there (other
    # code, or a program whose choices changed) is not resuming, and gets
    # none of them.
    diverged = Enum.find(calls, &diverged?(&1, recorded))
    calls = Enum.reject(calls, &MapSet.member?(answered, &1["seq"]))

    cond do
      diverged ->
        handle_info(
          {:task_result, task_id,
           {:error,
            "The program's call #{diverged["seq"]} (#{diverged["name"]}) is not the call on record at that point (#{recorded[diverged["seq"]]["name"]}), so the program cannot be resumed. Run it again as a new program."}},
          state
        )

      calls == [] ->
        # Nothing new to run: the worker paused on calls already answered.
        handle_info({:task_result, task_id, {:error, "The program paused without a new tool call."}}, state)

      MapSet.size(answered) + length(calls) > CodeMode.max_inner_calls() ->
        handle_info(
          {:task_result, task_id, {:error, "The program made more than #{CodeMode.max_inner_calls()} tool calls. Split the work into smaller programs."}},
          state
        )

      true ->
        offered =
          Catalog.for_account(state.account_id,
            extra: state.subagent_def.tools,
            gard: state.gard_id,
            agent: subagent_agent(state)
          )

        functions = code_functions(state)

        dispatched =
          Enum.flat_map(calls, fn call ->
            block = %{
              "id" => CodeMode.inner_id(tc["id"], call["seq"]),
              "name" => call["name"],
              "arguments" => if(is_map(call["arguments"]), do: call["arguments"], else: %{}),
              "parent" => tc["id"],
              "seq" => call["seq"],
              # The model's run_code call, to send back once this is answered.
              "code_call" => tc
            }

            # A call already in the journal goes out again with the key and
            # to the gard its first dispatch recorded, as a model's call
            # resumed from the log does (`idempotency_keys/3`, `tool_gard/3`).
            first = Map.get(recorded, call["seq"], %{})
            block = if Map.has_key?(first, "gard"), do: Map.put(block, "dispatch_gard", first["gard"]), else: block
            tool = Enum.find(offered, &(&1.name == block["name"]))

            idempotency =
              cond do
                is_binary(first["idempotency_key"]) -> %{side_effect?: true, idempotency_key: first["idempotency_key"]}
                tool -> Idempotency.context(state.run, state.step, block, tool)
                true -> %{}
              end

            key = Map.get(idempotency, :idempotency_key)

            unless MapSet.member?(logged, call["seq"]) do
              append(state.run, Events.tool_call(%{
                "tool_call_id" => block["id"],
                "name" => to_string(block["name"]),
                "arguments" => block["arguments"],
                "step" => state.step,
                "side_effect" => Map.get(idempotency, :side_effect?, false),
                "idempotency_key" => key,
                "gard" => tool_gard(offered, block, state),
                "parent_tool_call_id" => tc["id"],
                "seq" => call["seq"]
              }))
            end

            case inner_refusal(state, offered, functions, block) do
              nil ->
                block = Map.put(block, "idempotency_key", key)
                [{dispatch_worker_call(state, offered, block, key), {:inner, block}}]

              reason ->
                record_tool_health(state, block["id"], to_string(block["name"]), "error", reason, nil)
                append_inner_result(state, block, reason, true, %{})
                []
            end
          end)

        tasks = Map.merge(remaining_tasks, Map.new(dispatched))

        # Calls refused before dispatch are already in the journal: if none
        # went out, the program goes straight back.
        tasks =
          if dispatched == [],
            do: Map.put(tasks, dispatch_code(state, offered, tc), {:worker, tc}),
            else: tasks

        {:noreply, rearm_tool_timer(%{state | pending_tool_tasks: %{pending | tasks: tasks}})}
    end
  end

  defp inner_result(state, pending, block, result, remaining_tasks) do
    {is_error?, content, extra, duplicate?} =
      case result do
        {:ok, content, :duplicate} -> {false, content, %{}, true}
        {:ok, content} -> {false, content, %{}, false}
        {:error, reason} -> {true, tool_error_content(block, reason), %{}, false}
        {:paused, _} -> {true, "A tool that is not run_code answered paused.", %{}, false}
        other -> {true, inspect(other), %{}, false}
      end

    if duplicate?, do: record_duplicate(state, block, block["idempotency_key"])

    record_tool_health(
      state,
      block["id"],
      block["name"],
      cond do
        duplicate? -> "duplicate"
        result == {:error, :timeout} -> "timeout"
        is_error? -> "error"
        true -> "ok"
      end,
      content,
      elapsed_ms(Map.get(pending, :dispatched_at))
    )

    append_inner_result(state, block, content, is_error?, extra)

    parent = block["parent"]
    siblings_out? = Enum.any?(remaining_tasks, &match?({_, {:inner, %{"parent" => ^parent}}}, &1))

    tasks =
      if siblings_out? do
        remaining_tasks
      else
        offered = Catalog.for_account(state.account_id, extra: state.subagent_def.tools, gard: state.gard_id, agent: subagent_agent(state))
        tc = block["code_call"]
        Map.put(remaining_tasks, dispatch_code(state, offered, tc), {:worker, tc})
      end

    {:noreply, rearm_tool_timer(%{state | pending_tool_tasks: %{pending | tasks: tasks}})}
  end

  # `:timeout` is what a call that sat in the queue with no worker to take it
  # ends in, from here or from the queue's own sweep.
  defp tool_error_content(tc, :timeout) do
    "No connected worker offers #{tc["name"]} right now. The call waited #{div(@task_timeout_ms, 60_000)} minutes " <>
      "and was not carried out. Carry on without it; calling it again now would wait as long."
  end

  defp tool_error_content(_tc, reason), do: if(Content.valid?(reason), do: reason, else: inspect(reason))

  defp append_inner_result(state, block, content, is_error?, extra) do
    append(
      state.run,
      Events.tool_result(
        Map.merge(
          %{
            "tool_call_id" => block["id"],
            "name" => to_string(block["name"]),
            "content" => content,
            "is_error" => is_error?,
            "step" => state.step,
            "parent_tool_call_id" => block["parent"],
            "seq" => block["seq"]
          }
          |> Messages.maybe_put("idempotency_key", block["idempotency_key"]),
          extra
        )
      )
    )
  end

  # Why a program may not make this call, or nil. The same checks a call from
  # the model gets: the tool policy and caller rules, two workers disagreeing
  # on the tool, a personal sign-in that is missing.
  defp inner_refusal(state, offered, functions, block) do
    name = block["name"]

    cond do
      not is_binary(name) ->
        "A tool name must be a string."

      Builtins.builtin?(name) or name in [CodeMode.name(), OnDemand.name()] ->
        "#{name} cannot be called from a program. Call it directly."

      not Enum.any?(functions, &(&1.name == name)) ->
        "#{name} is not one of the functions this program can call."

      match?({:error, _, _}, Policy.authorize(state.subagent_def, name, policy_ctx(state, tool_packs(state), name))) ->
        {:error, _policy, reason} = Policy.authorize(state.subagent_def, name, policy_ctx(state, tool_packs(state), name))
        "#{name} is not allowed (#{reason})."

      elem(split_conflicted(state, [block]), 0) != [] ->
        "#{name} is served by workers with different definitions, so it is not available."

      true ->
        inner_sign_in_refusal(state, offered, block)
    end
  end

  defp inner_sign_in_refusal(state, offered, block) do
    named = state.subagent_def.tool_policy.credentials || []
    declared = offered |> Enum.find(&(&1.name == block["name"])) |> then(&((&1 && Map.get(&1, :credentials)) || []))

    case Enum.filter(declared, &(&1 in named)) do
      [] ->
        nil

      wanted_names ->
        agent_id = subagent_agent(state)
        person = Norns.OAuth.person_for(state.run.caller, state.subagent_def.caller_policy.owners)
        providers = oauth_providers(state.account_id, agent_id, named)
        wanted = wanted_names |> Enum.map(&providers[&1]) |> Enum.reject(&is_nil/1)

        case sign_in_state(wanted, state.account_id, agent_id, person) do
          :ok ->
            nil

          {:sign_in, provider} ->
            label = Norns.OAuth.label(provider)
            "#{label} isn't connected. Call #{block["name"]} directly (not from a program) so the person is asked to connect it."

          {:error, reason, name} ->
            Norns.OAuth.explain(reason, name)
        end
    end
  end

  defp rearm_tool_timer(state) do
    cancel_timer(state.task_timer)
    %{state | task_timer: Process.send_after(self(), {:task_timeout, :tools}, @task_timeout_ms)}
  end

  defp make_system_result(state, block, name, kind, data, content, is_error?) do
    make_tool_result(state, block, name, content, is_error?, %{"kind" => kind, "data" => data})
  end

  defp make_tool_result(state, block, name, content, is_error?, extra) do
    # Resolved in-process: no latency worth measuring, but the result still
    # costs the context and the log what any other result does.
    record_tool_health(state, block["id"], name, if(is_error?, do: "error", else: "ok"), content, nil)

    append(state.run, Events.tool_result(Map.merge(%{
      "tool_call_id" => block["id"],
      "name" => name,
      "content" => content,
      "is_error" => is_error?,
      "step" => state.step
    }, extra)))

    broadcast(state, :tool_result, Map.merge(%{tool_call_id: block["id"], name: name, content: content}, atomize(extra)))

    result = %{role: "tool", tool_call_id: block["id"], name: name, content: content}
    result = Map.merge(result, atomize(extra))
    if is_error?, do: Map.put(result, :is_error, true), else: result
  end

  defp atomize(%{"kind" => kind, "data" => data}), do: %{kind: kind, data: data}

  defp atomize(_), do: %{}

  # Tool health (Norns.Tools.Health): one row per tool result.
  defp record_tool_health(state, tool_call_id, name, status, content, duration_ms) do
    Norns.Tools.Health.record(%{
      account_id: state.account_id,
      agent_id: state.run && Map.get(state.run, :agent_id),
      subagent_id: state.subagent_id,
      run_id: state.run && state.run.id,
      tool_call_id: tool_call_id,
      name: name,
      status: status,
      content: content,
      duration_ms: duration_ms,
      context_tokens: state.last_input_tokens
    })
  end

  # The worker calls still out when the step's timer fires.
  defp record_tool_timeouts(%{pending_tool_tasks: %{tasks: tasks} = pending} = state) do
    duration = elapsed_ms(Map.get(pending, :dispatched_at))

    Enum.each(tasks, fn
      {_task_id, {:worker, tc}} -> record_tool_health(state, tc["id"], tc["name"], "timeout", nil, duration)
      _ -> :ok
    end)
  end

  defp record_tool_timeouts(_state), do: :ok

  defp elapsed_ms(nil), do: nil
  defp elapsed_ms(started), do: System.monotonic_time(:millisecond) - started

  defp handle_pause_or_continue(state, wait_blocks, ask_blocks, regular_results, log_calls?) do
    cond do
      wait_blocks != [] ->
        [wait_block | _] = wait_blocks
        seconds = wait_seconds(get_in(wait_block, ["arguments", "seconds"]))
        reason = get_in(wait_block, ["arguments", "reason"]) || "Agent requested a delay"
        # A resumed wait sleeps only for what is left of it (`Replay`).
        remaining = wait_remaining(seconds, wait_block["wait_started_at"])

        if log_calls? do
          append(state.run, Events.tool_call(%{
            "tool_call_id" => wait_block["id"],
            "name" => "wait",
            "arguments" => wait_block["arguments"],
            "step" => state.step
          }))
        end

        append(state.run, Events.build("waiting_for_timer", %{
          "tool_call_id" => wait_block["id"],
          "seconds" => seconds,
          "remaining_seconds" => remaining,
          "reason" => reason,
          "step" => state.step
        }))

        broadcast(state, :waiting_timer, %{seconds: remaining, reason: reason})

        timer_ref = Process.send_after(self(), {:timer_complete, wait_block["id"], regular_results, log_calls?}, remaining * 1000)

        # An ask_human in the same turn goes after the wait, not before it: a
        # model that says "wait until 9, then ask" in one breath means that.
        {:noreply,
         %{state
           | status: :waiting_timer,
             task_timer: timer_ref,
             pending_wait: %{pending_results: regular_results, ask_blocks: ask_blocks}}}

      ask_blocks != [] ->
        [ask_block | _] = ask_blocks
        # An ask_human, or a tool call parked until the person signs in
        # (`resolve_sign_ins`), which asks its own question.
        question = ask_block["credential_question"] || get_in(ask_block, ["arguments", "question"]) || ""
        name = ask_block["name"] || "ask_human"

        if log_calls? do
          append(state.run, Events.tool_call(%{
            "tool_call_id" => ask_block["id"],
            "name" => name,
            "arguments" => ask_block["arguments"],
            "step" => state.step
          }))
        end

        # Derived from the step and the id (`Runs.question_id/2`), so the
        # resumed process re-parks under the same identity.
        question_id = Runs.question_id(state.step, ask_block["id"])

        event =
          Events.build("waiting_for_user", Messages.maybe_put(%{
            "tool_call_id" => ask_block["id"],
            "question" => question,
            "step" => state.step
          }, "credential", ask_block["credential"]))

        # A reply is checked against the questions in the log, so a question
        # the log refused is never asked: parked anyway, an answer to an
        # earlier one could be taken for it.
        case append(state.run, event) do
          {:ok, %{inserted_at: asked_at}} ->
            broadcast(state, :waiting_for_user, %{tool_call_id: ask_block["id"], question_id: question_id, question: question})

            # Surface the pause on the run itself so polling clients can tell
            # "working" from "waiting on you" without scraping the event log.
            {:ok, run} = Runs.update_run(state.run, %{status: "waiting"})

            {:noreply,
             %{state
               | run: run,
                 status: :waiting,
                 pending_human: %{
                   tool_call_id: ask_block["id"],
                   question_id: question_id,
                   asked_at: asked_at,
                   name: name,
                   credential: ask_block["credential"],
                   question: question,
                   pending_results: regular_results,
                   log_calls?: log_calls?
                 }}}

          {:error, reason} ->
            error = Errors.classify({:validation, :question_not_recorded, "The run's question could not be recorded, so it was not asked"})
            error = %{error | details: %{reason: append_error(reason)}}
            state = %{state | messages: state.messages ++ regular_results}
            {:noreply, complete_with_error(state, error, "terminal")}
        end

      true ->
        messages = state.messages ++ regular_results
        state = %{state | messages: messages, status: :running}
        state = maybe_checkpoint(state, :tool_result)
        {:noreply, state, {:continue, :llm_loop}}
    end
  end

  # The answer to an LLM call given up on while it was out (its run
  # superseded or cancelled, or the call timed out). It was paid for, so its
  # usage goes on the log of the run that made it; it was not asked for any
  # more, so it goes nowhere else.
  @impl true
  def handle_info({:task_result, task_id, result}, %{abandoned_llm: abandoned} = state)
      when is_map_key(abandoned, task_id) do
    {entry, abandoned} = Map.pop(abandoned, task_id)
    {:noreply, record_abandoned_llm(%{state | abandoned_llm: abandoned}, entry, result)}
  end

  def handle_info({:debounce_done, run_id}, %{status: :debouncing, run: %{id: run_id}} = state) do
    {:noreply, %{state | status: :running, task_timer: nil, debounce: nil}, {:continue, :llm_loop}}
  end

  def handle_info({:debounce_done, _run_id}, state), do: {:noreply, state}

  def handle_info(
        {:task_result, task_id, result},
        %{status: :awaiting_llm, pending_llm_task: task_id, pending_compaction: %{} = compaction} = state
      ) do
    cancel_timer(state.task_timer)
    state = %{state | status: :running, pending_llm_task: nil, task_timer: nil, pending_compaction: nil}

    case result do
      {:ok, %{"content" => summary} = resp} when (is_binary(summary) and summary != "") or is_map(summary) ->
        usage = worker_usage(resp["usage"])

        state = add_usage(state, usage["input_tokens"], usage["output_tokens"])
        served = %{model: served_model(resp, state), shared_worker: resp["shared_worker"] == true, own_key: resp["own_key"] == true}
        {:noreply, apply_compaction(state, compaction, summary, usage, served), {:continue, :llm_loop}}

      other ->
        # No summary: carry on uncompacted and try again after the next response.
        Logger.warning("Compaction returned no summary (#{inspect(other, limit: 5)}); continuing uncompacted")
        {:noreply, %{state | last_input_tokens: nil}, {:continue, :llm_loop}}
    end
  end

  def handle_info({:task_result, task_id, result}, %{status: :awaiting_llm, pending_llm_task: task_id} = state) do
    cancel_timer(state.task_timer)
    state = %{state | status: :running, pending_llm_task: nil, task_timer: nil}

    case result do
      {:ok, %{"finish_reason" => finish_reason, "usage" => usage} = resp} ->
        response = %{
          content: resp["content"] || "",
          final_output: resp["final_output"],
          tool_calls: resp["tool_calls"] || [],
          finish_reason: finish_reason,
          usage: worker_usage(usage),
          model: served_model(resp, state),
          shared_worker: resp["shared_worker"] == true,
          own_key: resp["own_key"] == true
        }

        state =
          %{state | retry_count: 0, last_input_tokens: response.usage["input_tokens"], context_tokens: response.usage["input_tokens"]}
          |> add_usage(response.usage["input_tokens"], response.usage["output_tokens"])

        handle_llm_response(state, response)

      # The worker no longer holds the history the delta was built on. Not a
      # model failure: resend the whole list at the same step, no retry
      # counted, no event — the request already logged stands.
      {:error, "message_cache_miss"} ->
        Logger.info("LLM worker lost the history cache for run #{state.run.id}; resending in full")
        {:noreply, %{state | llm_cache: nil, step: state.step - 1}, {:continue, :llm_loop}}

      {:error, reason} ->
        handle_llm_error(%{state | llm_cache: nil}, reason)
    end
  end

  # Tool result arriving while awaiting tools
  def handle_info({:task_result, task_id, result}, %{status: :awaiting_tools, pending_tool_tasks: pending} = state)
      when not is_nil(pending) do
    case Map.pop(pending.tasks, task_id) do
      {nil, _} ->
        # Unknown task ID — ignore
        {:noreply, state}

      # A code-mode program stopped at calls to tools (Norns.Tools.Code).
      {{:worker, %{"name" => @code_tool} = tc}, remaining_tasks} when is_tuple(result) and elem(result, 0) == :paused ->
        code_paused(state, pending, task_id, tc, elem(result, 1), remaining_tasks)

      # The result of a call a program made.
      {{:inner, block}, remaining_tasks} ->
        inner_result(state, pending, block, result, remaining_tasks)

      {{_kind, tc}, remaining_tasks} ->
        # Build the tool result as a neutral message. A sub-subagent outcome
        # arrives kinded; a worker result is content, forwarded verbatim.
        {status, content, extra, duplicate?} =
          case result do
            {:ok, {:kind, kind, data, content}} -> {:ok, content, %{"kind" => kind, "data" => data}, false}
            {:error, {:kind, kind, data, content}} -> {:error, content, %{"kind" => kind, "data" => data}, false}
            {:ok, content, :duplicate} -> {:ok, content, %{}, true}
            {:ok, content} -> {:ok, content, %{}, false}
            {:error, reason} -> {:error, tool_error_content(tc, reason), %{}, false}
          end

        tool_msg = %{
          role: "tool",
          tool_call_id: tc["id"],
          name: tc["name"],
          content: content
        }

        tool_msg = Map.merge(tool_msg, atomize(extra))
        tool_msg = if status == :error, do: Map.put(tool_msg, :is_error, true), else: tool_msg

        # Before the result, so the lookup for the earlier one cannot find the
        # result we are about to append and point the event at itself.
        if duplicate?, do: record_duplicate(state, tc, idempotency_key(pending, tc))

        record_tool_health(
          state,
          tc["id"],
          tc["name"],
          cond do
            duplicate? -> "duplicate"
            result == {:error, :timeout} -> "timeout"
            status == :error -> "error"
            true -> "ok"
          end,
          content,
          elapsed_ms(Map.get(pending, :dispatched_at))
        )

        # Log the result event
        append(
          state.run,
          Events.tool_result(Map.merge(%{
            "tool_call_id" => tc["id"],
            "name" => tc["name"],
            "content" => content,
            "is_error" => status == :error,
            "step" => state.step,
            # The result carries the key its call carried, so the log can be
            # asked "was this side effect already done in this run?" without
            # joining back to the call.
            "idempotency_key" => idempotency_key(pending, tc)
          }, extra))
        )

        broadcast(state, :tool_result, Map.merge(%{tool_call_id: tc["id"], name: tc["name"], content: content}, atomize(extra)))

        results = Map.put(pending.results, tc["id"], tool_msg)

        if map_size(remaining_tasks) == 0 do
          # All tools done
          cancel_timer(state.task_timer)
          maybe_invoke_test_hook(state, :after_tool_execution_before_result_persisted, %{results: Map.values(results), step: state.step})

          all_results = Map.values(results)

          state = %{state | pending_tool_tasks: nil, task_timer: nil}

          # A steer that waited for these calls goes ahead now that their
          # results are in the history. If it cannot, the run carries on
          # with the message folded in, as `queue` would.
          with %{policy: policy, opts: opts} <- state.steer,
               {:ok, _run_id, new_state, continue} <-
                 supersede(%{state | messages: state.messages ++ all_results}, policy, [], opts) do
            noreply(new_state, continue)
          else
            other ->
              state = note_supersede_failure(state, other)

              handle_pause_or_continue(
                state,
                pending.wait_blocks || [],
                pending.ask_blocks || [],
                all_results,
                pending.log_calls?
              )
          end
        else
          # Still waiting for more tools
          updated_pending = %{pending | tasks: remaining_tasks, results: results}
          {:noreply, %{state | pending_tool_tasks: updated_pending}}
        end

    end
  end

  def handle_info({:timer_complete, tool_call_id, pending_results, log_calls?}, %{status: :waiting_timer} = state) do
    # Timer fired — deliver the wait tool result and continue
    wait_result = make_system_result(state, %{"id" => tool_call_id}, "wait", "timer_completed", %{}, "", false)

    all_results = pending_results ++ [wait_result]
    ask_blocks = (state.pending_wait && state.pending_wait[:ask_blocks]) || []
    state = %{state | task_timer: nil, pending_wait: nil}

    handle_pause_or_continue(state, [], ask_blocks, all_results, log_calls?)
  end

  def handle_info({:task_timeout, task_id}, %{pending_llm_task: task_id, pending_compaction: %{}} = state) do
    Logger.warning("Compaction task #{task_id} timed out after #{@task_timeout_ms}ms; continuing uncompacted")
    state = abandon_llm_task(state, "timed_out")
    state = %{state | status: :running, pending_llm_task: nil, task_timer: nil, pending_compaction: nil, last_input_tokens: nil}
    {:noreply, state, {:continue, :llm_loop}}
  end

  # The call is given up on before the error is handled: a retry must find
  # the loop running with nothing pending, and the call's answer, if it
  # still comes, is logged as late rather than taken as this step's.
  def handle_info({:task_timeout, task_id}, %{pending_llm_task: task_id} = state) do
    Logger.warning("LLM task #{task_id} timed out after #{@task_timeout_ms}ms")
    state = abandon_llm_task(state, "timed_out")
    state = %{state | status: :running, pending_llm_task: nil, task_timer: nil, llm_cache: nil}
    handle_llm_error(state, {:timeout, "LLM task timed out — worker may have disconnected"})
  end

  def handle_info({:task_timeout, _task_id}, %{status: :awaiting_tools} = state) do
    cond do
      waiting_only_on_subagents?(state) ->
        # The timer covers the worker's calls in this step, and those are back.
        # What is left is a child run: it has its own step budget and its own
        # timeouts, and it may be parked on a question to a human, so how long
        # it takes says nothing about a worker having gone.
        {:noreply, %{state | task_timer: nil}}

      live_child_run?(state) ->
        # Our own bookkeeping says a worker is overdue; the database says a
        # child of this run is still going. Failing the parent on the weaker
        # of the two destroys a live tree, and "worker may have disconnected"
        # is then simply untrue. Re-arm instead of clearing: once the child
        # is done, a genuinely hung worker still gets caught on the next tick.
        Logger.warning(
          "Tool task timed out after #{@task_timeout_ms}ms, but a child run is still live — not failing the parent"
        )

        {:noreply, %{state | task_timer: Process.send_after(self(), {:task_timeout, :tools}, @task_timeout_ms)}}

      true ->
        # Taking the calls off the queue first: whatever happens to the run
        # now, a worker that arrives later must not carry them out.
        untaken = MapSet.new(Norns.Workers.TaskQueue.take(state.account_id, self()), & &1.task_id)
        waiting = Map.keys(state.pending_tool_tasks.tasks)

        if waiting != [] and Enum.all?(waiting, &(&1 in untaken)) do
          # No worker took any of these calls (a laptop that is asleep), so
          # nothing ran and nothing is in doubt: each is an ordinary failed
          # call the model can work around, not the end of the run.
          Logger.warning("No worker took #{length(waiting)} tool call(s) within #{@task_timeout_ms}ms; telling the model")
          Enum.each(waiting, &send(self(), {:task_result, &1, {:error, :timeout}}))
          {:noreply, %{state | task_timer: nil}}
        else
          Logger.warning("Tool task timed out after #{@task_timeout_ms}ms")
          record_tool_timeouts(state)
          {:noreply, complete_with_error(state, "Tool task timed out — worker may have disconnected")}
        end
    end
  end

  def handle_info({:task_timeout, _task_id}, state) do
    # Stale timeout — task already completed
    {:noreply, state}
  end

  def handle_info({:retry_llm, run_id}, %{status: :running, run: %{id: run_id}} = state) do
    {:noreply, state, {:continue, :llm_loop}}
  end

  # The run it was scheduled for was cancelled during the backoff (and maybe
  # another started since): retrying would resume a finished run.
  def handle_info({:retry_llm, _run_id}, state) do
    {:noreply, state}
  end

  # Child subagent completed — convert to task_result for existing pipeline
  def handle_info({:completed, %{run_id: child_run_id, output: output}}, %{status: :awaiting_tools} = state) do
    {:noreply,
     resolve_subagent(state, child_run_id, fn entry ->
       child_result(entry, %{id: child_run_id, output: output}, "completed")
     end)}
  end

  # Child subagent failed — convert to task_result error. An ask reads the
  # run for why: a cancelled door run is a decline.
  def handle_info({:error, %{run_id: child_run_id, error: error}}, %{status: :awaiting_tools} = state) do
    {:noreply,
     resolve_subagent(state, child_run_id, fn
       %{ask: nil} = entry ->
         child_result(entry, %{id: child_run_id, failure_metadata: %{"error" => error}}, "failed")

       entry ->
         child_run = Runs.get_run(child_run_id) || %{id: child_run_id, failure_metadata: %{"error" => error}}
         child_result(entry, child_run, "failed")
     end)}
  end

  # An ask's deadline: answer the parent timed_out, then stop the door's run.
  # Its failure broadcast finds no pending entry and is dropped.
  def handle_info({:ask_deadline, child_run_id}, %{status: :awaiting_tools} = state) do
    case state.pending_subagents[child_run_id] do
      %{ask: %{} = ask} ->
        state = resolve_subagent(state, child_run_id, fn _entry -> ask_timed_out(ask, child_run_id) end)
        cancel_asked_run(child_run_id)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:ask_deadline, _child_run_id}, state), do: {:noreply, state}

  # Ignore child PubSub events we don't act on. A reattached child is resumed
  # by its parent, so `:agent_resumed` reaches us too.
  def handle_info({event, %{subagent_id: _}}, state)
      when event in [
             :completed,
             :error,
             :agent_started,
             :agent_resumed,
             :llm_response,
             :tool_call,
             :tool_result,
             :waiting_timer,
             :waiting_for_user
           ] do
    {:noreply, state}
  end

  def handle_info({:runtime_hook_reply, _hook, _action}, state) do
    {:noreply, state}
  end

  def handle_info({:task_result, _task_id, _result}, state) do
    # Stale task result — ignore
    {:noreply, state}
  end

  # The run ended with words taken in that never reached the model: they
  # start the next run, on the gard the last one had. The first is its
  # message and the rest follow it, each a turn of its own as typed.
  def handle_info(:start_interjected, %{status: :idle, interjections: [first | rest]} = state) do
    case start_run(%{state | interjections: []}, first, trigger_type: "message", gard_id: state.gard_id) do
      {:ok, state} ->
        Enum.each(rest, &append(state.run, Events.user_message(%{"content" => &1, "step" => 0})))
        {:noreply, %{state | interjections: rest}, {:continue, :llm_loop}}

      # Another run is active in the conversation. Its log, not this
      # process, holds what was said into it from here on.
      {:error, :busy} ->
        Logger.warning("Conversation #{state.conversation_key}: dropped #{length(state.interjections)} interjection(s), another run is active")
        state = %{state | interjections: []}

        case adoptable(state) do
          {:one, run_id} -> {:noreply, state, {:continue, {:resume, run_id}}}
          _ -> {:noreply, state}
        end
    end
  end

  # A message held while the conversation's active run was taken up
  # (`handle_call/3`, idle): answered now, against that run.
  def handle_info({:deferred_send, from, content, opts}, state) do
    case handle_call({:send_message, content, opts}, from, state) do
      {:reply, reply, state} ->
        GenServer.reply(from, reply)
        {:noreply, state}

      {:reply, reply, state, continue} ->
        GenServer.reply(from, reply)
        {:noreply, state, continue}

      other ->
        other
    end
  end

  # Recovery found the conversation's active run with no process on it but
  # this one, idle (`ResumeSubagents`): take it up.
  def handle_info({:adopt, run_id}, %{status: :idle} = state) do
    case adoptable(state) do
      {:one, ^run_id} -> {:noreply, state, {:continue, {:resume, run_id}}}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:adopt, _run_id}, state), do: {:noreply, state}

  # Another message started a run first. The words are this run's now, so
  # they go in its log too, where a resume will look for them.
  def handle_info(:start_interjected, %{run: %{} = run, interjections: [_ | _]} = state) do
    Enum.each(state.interjections, &append(run, Events.user_message(%{"content" => &1, "step" => state.step})))
    {:noreply, state}
  end

  def handle_info(:start_interjected, state), do: {:noreply, state}

  def handle_info(:idle_check, state) do
    arm_idle_check()

    if quiescent?(state) do
      mark = idle_mark(state)
      now = System.monotonic_time(:millisecond)

      case state.idle do
        {^mark, since} ->
          if may_stop?(now - since) do
            {:stop, :normal, hand_off_abandoned(state)}
          else
            {:noreply, state, :hibernate}
          end

        _ ->
          {:noreply, %{state | idle: {mark, now}}, :hibernate}
      end
    else
      {:noreply, %{state | idle: nil}}
    end
  end

  # -- Internal --

  defp dispatch_llm(state) do
    state = state |> fold_interjections() |> Map.update!(:step, &(&1 + 1))

    # Resolved at dispatch time, through the same catalog the API and the
    # tools page read, so what a subagent is offered and what we say it is
    # offered cannot drift apart.
    # The subagent's active goal (Norns.Goals), read fresh each step: its
    # built-ins are offered only while there is one, and the goal rides in
    # the envelope for the worker to put in the prompt.
    goal = Norns.Goals.active_goal(state.subagent_id)

    goal_tools =
      if(goal, do: Norns.Goals.builtin_names(), else: []) ++
        if(Norns.Goals.checker?(state.subagent_id), do: Norns.Goals.checker_builtin_names(), else: [])

    all_tools =
      Catalog.for_account(state.account_id,
        extra: state.subagent_def.tools,
        policy: state.subagent_def.tool_policy,
        gard: state.gard_id,
        agent: subagent_agent(state),
        goal_tools: goal_tools
      )
      |> then(&Policy.filter_for_caller(state.subagent_def, state.run.caller, &1))

    messages_for_llm = apply_context_strategy(state)

    # With tools loaded on demand, the model gets most of its tools by name
    # only, inside find_tools, and the definitions of what it loaded.
    # In code mode (Norns.Tools.Code) the model also gets run_code, listing
    # the tools it can call from a program, or only that in their place.
    policy = state.subagent_def.tool_policy

    {all_tools, deferred} =
      CodeMode.shape(all_tools, policy, fn tools ->
        if OnDemand.enabled?(policy),
          do: OnDemand.split(tools, policy, messages_for_llm),
          else: {tools, []}
      end)

    tools = Enum.map(all_tools, &Tool.to_api_format/1)

    # The def's prompt goes out verbatim. The conversation summary and the
    # date ride in the envelope; the worker composes the prompt the model
    # sees (Format.compose_system_prompt/1) — core writes no prose.
    system_prompt = state.subagent_def.system_prompt
    summary = conversation_summary(state)

    append(
      state.run,
      Events.llm_request(
        %{
          "step" => state.step,
          "message_count" => length(messages_for_llm),
          "system_prompt" => system_prompt,
          "summary" => summary,
          "model" => state.subagent_def.model,
          # Names only. Enough to tell later whether the model called something it
          # was never offered, or was offered tools and ignored them — neither of
          # which is recoverable from the log without this. Full schemas would
          # bloat every row for no analytical gain.
          "tools" => Enum.map(all_tools, & &1.name)
        }
        |> Messages.maybe_put("deferred_tools", if(deferred != [], do: length(deferred)))
        |> Messages.maybe_put("goal_id", goal && goal.id)
        |> put_opening_history(state, messages_for_llm)
      )
    )

    # Dispatch LLM call to worker — non-blocking, neutral format
    llm_task = %{
      model: state.subagent_def.model,
      system_prompt: system_prompt,
      summary: summary,
      # What the subagent is working toward, as data (Norns.Goals.describe/1);
      # nil without an active goal. The worker writes it into the prompt.
      goal: Norns.Goals.envelope(goal),
      date: Date.to_iso8601(Date.utc_today()),
      messages: messages_for_llm,
      tools: tools,
      # Workers skip their own tool-result elision when core manages the
      # context; the policy is envelope, not content.
      context_policy: envelope_context_policy(state.subagent_def.context_policy),
      # The cap on this response. nil leaves it to the worker.
      max_tokens: state.subagent_def.max_tokens,
      subagent_id: state.subagent_id,
      run_id: state.run.id,
      # Who the run acts for, for a worker that composes the prompt or
      # meters by person. Tool tasks carry it too.
      caller: state.run.caller || %{},
      step: state.step
    }
    |> put_model_key(state)

    {:ok, task_id, dispatched} =
      WorkerRegistry.dispatch_llm_task(state.account_id, llm_task,
        from_pid: self(),
        gard: state.gard_id,
        agent: subagent_agent(state),
        delta: history_delta(state, messages_for_llm)
      )

    timer = Process.send_after(self(), {:task_timeout, task_id}, @task_timeout_ms)

    {:noreply,
     %{
       state
       | status: :awaiting_llm,
         pending_llm_task: task_id,
         task_timer: timer,
         llm_cache: remember_sent(dispatched, messages_for_llm)
     }}
  end

  # The history a run started from is what its first request carried; replay
  # and fork read it back from there (`Replay`). Later requests record the
  # count only: what they add is already in the log as `llm_response` and
  # `tool_result`, and copying the whole list on every step grew a run's
  # storage with the square of its length.
  defp put_opening_history(payload, %{step: 1}, messages), do: Map.put(payload, "messages", messages)
  defp put_opening_history(payload, _state, _messages), do: payload

  # The history is the bulk of the task over the wire, and almost all of it
  # is what the worker saw last step. A worker that keeps it gets the change
  # instead, as long as the same connection serves the run (`HistoryDelta`).
  # Another worker, a reconnect, or a cache the worker dropped all fall back
  # to the full list — the last by the worker saying so.
  defp history_delta(%{llm_cache: %{worker: worker, messages: previous}}, next) do
    case HistoryDelta.compute(previous, next) do
      {:delta, delta} -> {worker, delta}
      :full -> nil
    end
  end

  defp history_delta(_state, _next), do: nil

  defp remember_sent(%{worker: worker, caches?: true}, messages) when is_pid(worker),
    do: %{worker: worker, messages: messages}

  defp remember_sent(_dispatched, _messages), do: nil

  # -- Compaction --
  #
  # A `context_policy` on the def folds the older history into a summary once
  # an LLM response reports `compact_at` input tokens. The summarisation is an
  # LLM task like any other (`purpose: "compact"`): the worker writes the
  # prose and the summary comes back as content, which core stores in
  # `context_compacted`, in the next checkpoint, and on the conversation,
  # without reading it.

  defp compaction_needed(%{subagent_def: %{context_policy: %{compact_at: at, keep: keep}}, last_input_tokens: tokens} = state)
       when is_integer(tokens) and tokens >= at do
    drop = ContextWindow.pair_boundary(state.messages, max(length(state.messages) - keep, 0))
    if drop > 0, do: %{drop: drop}, else: nil
  end

  defp compaction_needed(_state), do: nil

  defp dispatch_compaction(state, %{drop: drop} = compaction) do
    task = %{
      purpose: "compact",
      model: state.subagent_def.model,
      system_prompt: state.subagent_def.system_prompt,
      summary: state.summary,
      date: Date.to_iso8601(Date.utc_today()),
      messages: Enum.take(state.messages, drop),
      tools: [],
      subagent_id: state.subagent_id,
      run_id: state.run.id,
      step: state.step
    }
    |> put_model_key(state)

    # Always the full prefix, never a delta: it is a slice to summarise, not
    # the history, and the worker leaves its cache alone for it.
    {:ok, task_id, _dispatched} =
      WorkerRegistry.dispatch_llm_task(state.account_id, task,
        from_pid: self(),
        gard: state.gard_id,
        agent: subagent_agent(state)
      )

    timer = Process.send_after(self(), {:task_timeout, task_id}, @task_timeout_ms)

    {:noreply,
     %{state | status: :awaiting_llm, pending_llm_task: task_id, task_timer: timer, pending_compaction: compaction}}
  end

  defp apply_compaction(state, %{drop: drop}, summary, usage, served) do
    kept = Enum.drop(state.messages, drop)

    payload = %{
      "step" => state.step,
      "dropped" => drop,
      "kept" => length(kept),
      "summary" => summary,
      "usage" => usage,
      "model" => served.model
    }

    payload = if served.shared_worker, do: Map.put(payload, "shared_worker", true), else: payload
    payload = if served.own_key, do: Map.put(payload, "own_key", true), else: payload
    append(state.run, Events.context_compacted(payload))

    state = %{state | messages: kept, summary: summary, last_input_tokens: nil, context_tokens: nil}

    # A checkpoint right away, whatever the policy, so the summary is in the
    # log twice: here and on `context_compacted`. A marker like every other
    # checkpoint — replay drops the prefix from the event, not from a copy.
    append(state.run, Events.checkpoint_saved(%{
      "step" => state.step,
      "message_count" => length(kept),
      "summary" => summary
    }))

    broadcast(state, :context_compacted, %{step: state.step, dropped: drop, kept: length(kept)})
    persist_conversation_messages(state)
  end

  defp envelope_context_policy(%{compact_at: at, keep: keep}), do: %{compact_at: at, keep: keep}
  defp envelope_context_policy(_), do: nil

  # The token counts core keeps from a worker's usage report. Cache reads
  # and writes are already inside input_tokens; the counts only say how
  # many, since providers price them differently from plain input.
  defp worker_usage(usage) do
    usage = if is_map(usage), do: usage, else: %{}

    base = %{
      "input_tokens" => usage["input_tokens"] || 0,
      "output_tokens" => usage["output_tokens"] || 0
    }

    Enum.reduce(["cache_read_tokens", "cache_write_tokens"], base, fn key, acc ->
      case usage[key] do
        n when is_integer(n) -> Map.put(acc, key, n)
        _ -> acc
      end
    end)
  end

  # The model that served the call, as the worker reports it; the one the
  # def asked for when it does not. Kept beside usage so a call can be
  # priced from its own event.
  defp served_model(%{"model" => model}, _state) when is_binary(model) and model != "", do: model
  defp served_model(_resp, state), do: state.subagent_def.model

  defp add_usage(state, input_tokens, output_tokens) do
    state = %{state |
      input_tokens: state.input_tokens + input_tokens,
      output_tokens: state.output_tokens + output_tokens
    }

    {:ok, run} = Runs.update_run(state.run, %{input_tokens: state.input_tokens, output_tokens: state.output_tokens})
    %{state | run: run}
  end

  defp handle_llm_response(state, response) do
    # Build event payload in neutral format
    event_payload = %{
      "content" => response.content,
      "tool_calls" => response.tool_calls,
      "finish_reason" => response.finish_reason,
      "usage" => response.usage,
      "model" => response.model,
      "step" => state.step
    }

    event_payload = if response[:shared_worker], do: Map.put(event_payload, "shared_worker", true), else: event_payload
    event_payload = if response[:own_key], do: Map.put(event_payload, "own_key", true), else: event_payload

    append(state.run, Events.llm_response(event_payload))

    # Build assistant message in neutral format
    assistant_msg =
      if response.tool_calls != [] do
        %{role: "assistant", content: response.content, tool_calls: response.tool_calls}
      else
        %{role: "assistant", content: response.content}
      end

    messages = state.messages ++ [assistant_msg]
    state = %{state | messages: messages}
    state = maybe_checkpoint(state, :llm_response)

    broadcast(state, :llm_response, %{
      step: state.step,
      finish_reason: response.finish_reason,
      content: response.content,
      tool_calls: response.tool_calls
    })

    case response.finish_reason do
      "stop" ->
        {:noreply, complete_successfully(state, response)}

      "tool_call" ->
        repeats = repeated_steps(state.messages)

        if repeats >= loop_guard_repeats() do
          error =
            Errors.classify(
              {:policy, :loop_detected,
               "Loop detected: the same tool calls #{repeats} steps in a row (#{Enum.map_join(response.tool_calls, ", ", &call_name/1)})"}
            )

          {:noreply, complete_with_error(state, %{error | details: %{repeats: repeats}}, "terminal")}
        else
          {:noreply, state, {:continue, {:execute_tools, response.tool_calls}}}
        end

      "length" ->
        # The turn hit the output cap. What came back is real, only cut
        # short, so the run completes rather than throwing it away. The
        # truncation rides on the llm_response event as finish_reason,
        # which is how a client knows to say so.
        Logger.warning(
          "run #{state.run.id} step #{state.step}: response truncated at the output limit"
        )

        {:noreply, complete_successfully(state, response)}

      other ->
        Logger.info("Unknown finish_reason #{inspect(other)}, treating as stop")
        {:noreply, complete_successfully(state, response)}
    end
  end

  # -- Spend caps and loop guard --

  # The Agent's spend this hour and today against its caps
  # (`Norns.Agents.Control`), checked before every LLM call.
  defp over_budget(%{subagent: %{agent_id: agent_id}, account_id: account_id}) when not is_nil(agent_id) do
    case Norns.Agents.Control.check_budget(account_id, agent_id) do
      {:over, over} -> over
      :ok -> nil
    end
  end

  defp over_budget(_state), do: nil

  # The run fails, then the Agent pauses until the window ends. The pause
  # cancels the Agent's other runs, so it runs outside this process: a
  # cancel of a run this process held would call back into it.
  defp fail_over_budget(state, over) do
    error = Errors.classify({:policy, :budget_exceeded, Norns.Agents.Control.budget_message(over)})

    details = %{
      window: Atom.to_string(over.window),
      cap_usd: Decimal.to_string(over.cap, :normal),
      spent_usd: Decimal.to_string(Decimal.round(over.spent, 4), :normal),
      resets_at: DateTime.to_iso8601(over.resets_at)
    }

    state = complete_with_error(state, %{error | details: details}, "terminal")
    account_id = state.account_id
    agent_id = state.subagent.agent_id
    Task.start(fn -> Norns.Agents.Control.pause_for_budget(account_id, agent_id, over) end)
    state
  end

  # The operator's limits on the account (`Norns.Limits`), such as a hosted
  # account's credit balance. Self-hosted: always nil.
  defp limits_refusal(%{subagent: %{agent_id: agent_id}, account_id: account_id, run: %{id: run_id}} = state) do
    # `own_key`: the call goes out on the Agent's own model key
    # (`Norns.Agents.ModelKeys`), so it costs the operator nothing.
    own_key = Norns.Agents.ModelKeys.provider_for(state.subagent_def.model) in Map.keys(agent_model_keys(agent_id))

    case Norns.Limits.check_llm(%{account_id: account_id, agent_id: agent_id, run_id: run_id, own_key: own_key}) do
      {:refuse, reason, message} -> {reason, message}
      _ -> nil
    end
  end

  defp limits_refusal(_state), do: nil

  defp agent_model_keys(nil), do: %{}

  defp agent_model_keys(agent_id) do
    case Norns.Repo.get(Norns.Agents.Agent, agent_id) do
      %{model_keys: %{} = keys} -> keys
      _ -> %{}
    end
  end

  # A stand-in for the Agent's own key for the model's provider, when it has
  # one (`Norns.Agents.ModelKeys`). The worker calls the model through the
  # gateway with it; without one it uses its own key.
  defp put_model_key(task, state) do
    case Norns.Agents.ModelKeys.for_task(state.account_id, subagent_agent(state), task.model, state.run.id) do
      nil -> task
      model_key -> Map.put(task, :model_key, model_key)
    end
  end

  # The run fails, then the Agent pauses with the operator's reason, outside
  # this process for the same reason as `fail_over_budget/2`. It stays paused
  # until someone resumes it (the operator, once the reason is gone).
  defp fail_refused(state, {reason, message}) do
    error = Errors.classify({:policy, String.to_atom(reason), message})
    state = complete_with_error(state, error, "terminal")
    account_id = state.account_id

    case state.subagent.agent_id do
      nil ->
        :ok

      agent_id ->
        Task.start(fn ->
          with %Norns.Agents.Agent{} = agent <- Norns.Repo.get_by(Norns.Agents.Agent, id: agent_id, account_id: account_id) do
            Norns.Agents.Control.pause(agent, reason: reason)
          end
        end)
    end

    state
  end

  # The run's goal against its own budget (`Norns.Goals`), over the whole
  # life of the goal rather than an hour or a day.
  defp goal_over_budget(%{run: %{goal_id: goal_id}}) when is_integer(goal_id) do
    case Norns.Goals.check_budget(goal_id) do
      {:over, over} -> over
      :ok -> nil
    end
  end

  defp goal_over_budget(_state), do: nil

  # The run fails and the goal pauses until a person raises its budget or
  # resumes it; the subagent's scheduled runs wait meanwhile.
  defp fail_goal_over_budget(state, over) do
    error = Errors.classify({:policy, :budget_exceeded, Norns.Goals.budget_message(over)})

    details = %{
      goal_id: over.goal.id,
      budget_usd: Decimal.to_string(over.budget, :normal),
      spent_usd: Decimal.to_string(Decimal.round(over.spent, 4), :normal)
    }

    state = complete_with_error(state, %{error | details: details}, "terminal")
    Task.start(fn -> Norns.Goals.pause_for_budget(over) end)
    state
  end

  # The run's group against its budget (`Norns.Runs.Groups`), over the
  # group's whole life.
  defp group_over_budget(%{run: %{group_id: group_id}}) when is_integer(group_id) do
    case Norns.Runs.Groups.check_budget(group_id) do
      {:over, over} -> over
      :ok -> nil
    end
  end

  defp group_over_budget(_state), do: nil

  # The run fails and the group stops taking runs. Other runs in the group
  # fail at their own next LLM call; the service that owns the group decides
  # what to do next (raise the budget, or give up).
  defp fail_group_over_budget(state, over) do
    error = Errors.classify({:policy, :budget_exceeded, Norns.Runs.Groups.budget_message(over)})

    details = %{
      group_id: over.group.id,
      budget_usd: Decimal.to_string(over.budget, :normal),
      spent_usd: Decimal.to_string(Decimal.round(over.spent, 4), :normal)
    }

    state = complete_with_error(state, %{error | details: details}, "terminal")
    Task.start(fn -> Norns.Runs.Groups.mark_over_budget(over) end)
    state
  end

  # How many steps in a row, ending with the latest, asked for the same tool
  # calls with the same arguments. A run that keeps doing exactly the same
  # thing is stuck; it fails at `loop_guard_repeats/0` instead of spending
  # until max_steps or the Agent's cap. Steps that differ in between (a
  # `wait`, another tool) reset the count.
  defp repeated_steps(messages) do
    fingerprints =
      messages
      |> Enum.reverse()
      |> Enum.filter(&(msg_field(&1, :role) == "assistant"))
      |> Enum.map(&step_fingerprint/1)

    case fingerprints do
      [nil | _] -> 0
      [latest | _] -> Enum.take_while(fingerprints, &(&1 == latest)) |> length()
      [] -> 0
    end
  end

  defp step_fingerprint(msg) do
    case msg_field(msg, :tool_calls) do
      calls when is_list(calls) and calls != [] ->
        calls |> Enum.map(&{call_name(&1), msg_field(&1, :arguments)}) |> Enum.sort()

      _ ->
        nil
    end
  end

  defp call_name(call), do: msg_field(call, :name)

  defp msg_field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp msg_field(_other, _key), do: nil

  defp loop_guard_repeats, do: Application.get_env(:norns, :loop_guard_repeats, 5)

  defp handle_llm_error(state, reason) do
    error = Errors.classify(reason)
    decision = ErrorPolicy.decision(error, state.retry_count)

    if state.subagent_def.on_failure == :retry_last_step and decision.action == :retry do
      retry_count = state.retry_count + 1

      Logger.warning(
        "LLM call failed (attempt #{retry_count}), retrying in #{decision.delay_ms}ms: #{inspect(reason)}"
      )

      append(
        state.run,
        Events.retry(%{
          "error" => error.message,
          "attempt" => retry_count,
          "delay_ms" => decision.delay_ms,
          "step" => state.step,
          "error_class" => Atom.to_string(error.class),
          "error_code" => Atom.to_string(error.code),
          "retry_decision" => decision.retry_decision
        })
      )

      state = %{state | step: state.step - 1, retry_count: retry_count}
      Process.send_after(self(), {:retry_llm, state.run.id}, decision.delay_ms)
      {:noreply, state}
    else
      Logger.error("LLM call failed: #{inspect(reason)}")
      {:noreply, complete_with_error(state, error, decision.retry_decision)}
    end
  end

  # The worker decides what the run's output is (`final_output`, see
  # Format.final_output/2) because deciding needs to read text. Core stores
  # what it was told; an older worker that reports no final_output gets the
  # last turn's content as-is.
  defp complete_successfully(state, response) do
    output = response.final_output || response.content || ""

    end_run(
      state,
      Events.run_completed(%{"output" => output}),
      %{status: "completed", output: Content.to_column(output), failure_metadata: %{}},
      fn state -> broadcast(state, :completed, %{output: output}) end
    )
  end

  defp complete_with_error(state, reason) when is_binary(reason) do
    error = Errors.classify({:internal, reason})
    complete_with_error(state, error, "terminal")
  end

  defp complete_with_error(state, %Errors.Error{} = error, retry_decision) do
    state = settle_open_tool_calls(state, error.message)

    payload =
      Errors.to_metadata(error)
      |> Map.put("retry_decision", retry_decision)

    end_run(
      state,
      Events.run_failed(payload),
      %{status: "failed", failure_metadata: Map.put(payload, "schema_version", Norns.Runtime.EventValidator.schema_version())},
      fn state -> broadcast(state, :error, %{error: error.message}) end
    )
  end

  # The end of a run is one write (`Runs.end_run/4`): its terminal event, its
  # row and the saved conversation commit together, so recovery never finds
  # an end in the log under an active row. The notice to a waiting lead and
  # the broadcast follow the commit. A log that already has an end (an
  # orphan cancel got there first) keeps it, and the process settles on it.
  defp end_run(state, {:ok, event}, attrs, announce) do
    case Runs.end_run(state.run, event, attrs, &persist_conversation_messages(%{state | run: &1})) do
      {:ok, state} ->
        Norns.Subagents.ChildNotice.enqueue(state.run)
        announce.(state)
        finish_run(state)

      {:error, :ended} ->
        settle_ended_run(state, Runs.terminal_event(state.run.id))
    end
  end

  # An event that fails validation is not logged, as before; the row still ends.
  defp end_run(state, {:error, reason}, attrs, announce) do
    Logger.error("Run #{state.run.id} ended with an invalid terminal event: #{inspect(reason)}")
    {:ok, state} = Runs.end_run(state.run, nil, attrs, &persist_conversation_messages(%{state | run: &1}))
    Norns.Subagents.ChildNotice.enqueue(state.run)
    announce.(state)
    finish_run(state)
  end

  # Resumed onto a log that already has an end: a crash between the end's
  # writes, from before they were one, or an orphan cancel. The log is the
  # record, so the row and the saved conversation are brought in line with it
  # and the process goes idle, without asking the model or a worker anything
  # again. Only a row still active is announced: a row that already ended
  # announced itself when it did.
  defp settle_ended_run(%{run: run} = state, event) do
    current = Runs.get_run!(run.id)

    if current.status in ["completed", "failed", "superseded"] do
      # Its end saved the conversation; the process goes on from what was saved.
      finish_run(reload_conversation(%{state | run: current, interjections: []}))
    else
      attrs = Runs.terminal_attrs(event)

      {:ok, state} =
        Runs.end_run(run, nil, attrs, fn run ->
          case event.event_type do
            # A superseded run's history went on in its successor, which owns
            # the conversation now: what was said to interrupt it is there,
            # and the process takes it up from there.
            "run_superseded" ->
              reload_conversation(%{state | run: run})

            # A run cancelled or failed with calls still out (an orphan
            # cancel settles none): each gets a result in the saved history,
            # the one the live end would give it, so every call is paired.
            # The log already ended: nothing is logged, sent or broadcast.
            "run_failed" ->
              state
              |> pair_open_tool_calls(event.payload["error"] || "The run ended.")
              |> Map.put(:run, run)
              |> persist_conversation_messages()

            _ ->
              persist_conversation_messages(%{state | run: run})
          end
        end)

      # A lead hears from a child that completed or failed. A superseded run
      # sends no notice live (`supersede/4`), so none here either.
      if event.event_type != "run_superseded", do: Norns.Subagents.ChildNotice.enqueue(state.run)

      state =
        case event.event_type do
          "run_completed" ->
            broadcast(state, :completed, %{output: event.payload["output"]})
            state

          "run_failed" ->
            broadcast(state, :error, %{error: event.payload["error"]})
            # A cancel is the person's word on the run; what they said into
            # it goes with it, as the live cancel drops it.
            if event.payload["error_code"] == "cancelled", do: %{state | interjections: []}, else: state

          "run_superseded" ->
            broadcast(state, :superseded, %{superseded_by_run_id: event.payload["superseded_by_run_id"], input_policy: event.payload["input_policy"]})
            %{state | interjections: []}
        end

      finish_run(state)
    end
  end

  defp reload_conversation(%{conversation: %{id: id}} = state) do
    conversation = Conversations.get_conversation!(id)
    %{state | conversation: conversation, messages: Messages.normalize(conversation.messages), summary: conversation.summary}
  end

  defp reload_conversation(state), do: state

  defp finish_run(state) do
    # What was said into the run and never reached the model is the next
    # run's message. Sent to ourselves because the many ways a run ends
    # return state, not a continue; a message that slips in first starts its
    # own run, and these join it instead (`:start_interjected`).
    if state.interjections != [], do: send(self(), :start_interjected)
    cancel_timer(state.task_timer)

    # What waited on the run is over with it. A late answer to any of these
    # finds no clause that acts while idle, and an idle check reads only
    # `status`, so nothing stale keeps the process alive.
    %{
      state
      | status: :idle,
        retry_count: 0,
        llm_cache: nil,
        steer: nil,
        debounce: nil,
        task_timer: nil,
        pending_llm_task: nil,
        pending_tool_tasks: nil,
        pending_subagents: %{},
        pending_wait: nil,
        pending_human: nil,
        pending_compaction: nil
    }
  end

  # -- Idle lifecycle (see moduledoc) --

  defp idle_config(key) do
    Keyword.get(Application.get_env(:norns, __MODULE__, []), key, @idle_defaults[key])
  end

  defp arm_idle_check, do: Process.send_after(self(), :idle_check, idle_config(:idle_check_ms))

  defp quiescent?(state) do
    state.status == :idle and state.interjections == [] and is_nil(state.steer) and is_nil(state.debounce)
  end

  # Changes when a run starts (its id) or when messages join the
  # conversation without one (an interrupt).
  defp idle_mark(state), do: {state.run && state.run.id, length(state.messages)}

  defp may_stop?(idle_for) do
    stop_ms = idle_config(:idle_stop_ms)

    is_integer(stop_ms) and idle_for >= stop_ms and
      Process.info(self(), :message_queue_len) == {:message_queue_len, 0}
  end

  # Before an idle stop: every call given up on gets an owner that outlives
  # this process. A call still queued was never sent and costs nothing, so
  # it is taken back first, and it cannot reach a worker in our name after
  # we look. `LateUsage` takes the rest before the registry points them at
  # it, so no answer arrives there unknown. An answer the registry sent us
  # before it moved the call is already in our mailbox (one sender, in
  # order), and is logged here.
  defp hand_off_abandoned(%{abandoned_llm: abandoned} = state) when map_size(abandoned) == 0, do: state

  defp hand_off_abandoned(%{abandoned_llm: abandoned} = state) do
    queued = state.account_id |> Norns.Workers.TaskQueue.take(self()) |> Enum.map(& &1.task_id)
    abandoned = Map.drop(abandoned, queued)
    :ok = LateUsage.adopt(abandoned)
    moved = WorkerRegistry.redirect(Map.keys(abandoned), Process.whereis(LateUsage))
    {kept, stayed} = Map.split(abandoned, moved)
    LateUsage.forget(Map.keys(stayed))

    state =
      Enum.reduce(stayed, %{state | abandoned_llm: kept}, fn {id, entry}, acc ->
        receive do
          {:task_result, ^id, result} -> record_abandoned_llm(acc, entry, result)
        after
          0 -> acc
        end
      end)

    %{state | abandoned_llm: %{}}
  end

  # -- Input policy --

  defp input_policy(state, opts) do
    SubagentDef.input_policy(Keyword.get(opts, :input_policy)) || state.subagent_def.input_policy
  end

  # A person's message under a policy with a window; launches and triggers
  # start at once, as they always have. Read fresh, so a policy changed
  # between runs applies to the next message.
  defp debounce_ms(state, opts) do
    if person?(opts) do
      state = refresh_subagent_def(state)
      SubagentDef.debounce_ms(state.subagent.model_config || %{}, input_policy(state, opts))
    else
      0
    end
  end

  defp begin_debounce(state, ms) do
    now = System.monotonic_time(:millisecond)
    timer = Process.send_after(self(), {:debounce_done, state.run.id}, ms)
    %{state | status: :debouncing, task_timer: timer, debounce: %{ms: ms, deadline: now + ms * @burst_cap}}
  end

  # Each message restarts the window, but a steady stream cannot hold the
  # run back past the deadline.
  defp rearm_debounce(%{debounce: %{ms: ms, deadline: deadline}} = state) do
    cancel_timer(state.task_timer)
    delay = min(ms, max(deadline - System.monotonic_time(:millisecond), 0))
    %{state | task_timer: Process.send_after(self(), {:debounce_done, state.run.id}, delay)}
  end

  # A message taken into the run under way: logged now, so a resume finds
  # it, and folded into the history before the next LLM call.
  defp take_in(%{run: run} = state, content) do
    append(run, Events.user_message(%{"content" => content, "step" => state.step}))
    broadcast(state, :user_message, %{run_id: run.id, content: content})
    %{state | interjections: state.interjections ++ [content]}
  end

  # A steer while tool calls are out waits for them (see the tool-result
  # clause), so a side effect a worker carried out lands in the history;
  # anywhere else the run is superseded now.
  defp steer(%{status: :awaiting_tools, run: run} = state, content, opts, policy) do
    {:reply, {:ok, run.id}, %{take_in(state, content) | steer: %{policy: policy, opts: opts}}}
  end

  defp steer(%{run: run} = state, content, opts, policy) do
    case supersede(state, policy, [content], opts) do
      {:ok, run_id, state, continue} ->
        case continue do
          nil -> {:reply, {:ok, run_id}, state}
          continue -> {:reply, {:ok, run_id}, state, continue}
        end

      error ->
        state = note_supersede_failure(%{state | steer: %{policy: policy, opts: opts}}, error)
        {:reply, {:ok, run.id}, take_in(state, content)}
    end
  end

  defp noreply(state, nil), do: {:noreply, state}
  defp noreply(state, continue), do: {:noreply, state, continue}

  defp note_supersede_failure(%{steer: %{policy: policy}} = state, {:error, reason}) do
    Logger.warning("Run #{state.run.id}: #{policy} fell back to queue: #{reason}")

    append(state.run, Events.supersede_failed(%{
      "input_policy" => Atom.to_string(policy),
      "reason" => to_string(reason),
      "step" => state.step
    }))

    %{state | steer: nil}
  end

  defp note_supersede_failure(state, _other), do: %{state | steer: nil}

  # End the run under way as superseded and, under steer, start the next
  # with every message it left unanswered: those taken in and not yet read
  # (`interjections`) and `said`. Returns `{:ok, run id for the reply,
  # state, continue | nil}` or `{:error, reason}`, having changed nothing.
  #
  # Everything the handover writes commits together or not at all: the
  # results settled for calls left open, the saved history, the old run's
  # end, and under steer the successor with all of its messages. Nothing
  # that cannot be undone happens before that commit: the timer is
  # cancelled, queued calls dropped and the broadcasts sent only after it.
  # A failure leaves the process as it was, to fall back to queue.
  defp supersede(%{run: old_run} = state, policy, said, opts) do
    with :ok <- supersede_allowed(state) do
      successor_id = if policy == :steer, do: Runs.reserve_run_id()

      Norns.Repo.transaction(fn ->
        {settled, announced} = settle_quietly(state, @superseded_message)
        new_state = handover(clear_for_supersede(settled), old_run, policy, state.interjections ++ said, said, opts, successor_id)

        case opt_in_hook(state, :supersede_commit, %{run_id: old_run.id}) do
          {:fail, reason} -> Norns.Repo.rollback(reason)
          _ -> {new_state, announced}
        end
      end)
      |> case do
        {:ok, {new_state, announced}} ->
          opt_in_hook(state, :supersede_committed, %{run_id: old_run.id, successor_id: successor_id})
          after_supersede(state, new_state, announced, policy, successor_id, opts)

        {:error, reason} ->
          # The successor's insert claimed its id; the old run is still this
          # process's.
          Norns.Subagents.Registry.claim_run(old_run.id)
          {:error, reason}
      end
    end
  end

  # The LLM call still out is kept as abandoned, so its late answer is
  # logged as usage only, priced by the model it was sent to.
  defp clear_for_supersede(state) do
    abandoned = abandon_llm_task(state, "superseded").abandoned_llm

    %{
      state
      | pending_llm_task: nil,
        pending_tool_tasks: nil,
        task_timer: nil,
        pending_human: nil,
        pending_wait: nil,
        pending_subagents: %{},
        pending_compaction: nil,
        interjections: [],
        steer: nil,
        debounce: nil,
        llm_cache: nil,
        retry_count: 0,
        abandoned_llm: abandoned
    }
  end

  # Inside the handover's transaction. Rolls it back on any failure.
  defp handover(state, old_run, :interrupt, unanswered, said, _opts, nil) do
    # Nothing starts; what was said waits in the conversation for its next run.
    Enum.each(said, &append(old_run, Events.user_message(%{"content" => &1, "step" => state.step})))

    state =
      %{state | messages: state.messages ++ Enum.map(unanswered, &%{role: "user", content: &1})}
      |> persist_conversation_messages()

    %{state | run: end_superseded!(old_run, superseded_event(state, :interrupt, nil), %{status: "superseded"})}
  end

  # The old run ends first, naming its successor's reserved id, and only
  # then is the successor inserted, so the conversation never has two
  # active runs. Every message the successor carries beyond its first is in
  # its log before the commit, so a death right after it loses none.
  defp handover(state, old_run, :steer, [first | rest], _said, opts, successor_id) do
    state = persist_conversation_messages(state)
    ended = end_superseded!(old_run, superseded_event(state, :steer, successor_id), %{status: "superseded"})

    run_opts =
      opts
      |> Keyword.put_new(:trigger_type, "message")
      |> Keyword.put_new(:gard_id, state.gard_id)
      |> Keyword.put(:supersedes_run_id, old_run.id)
      |> Keyword.merge(run_id: successor_id, announce: false)

    case start_run(state, first, run_opts) do
      {:ok, new_state} ->
        Enum.each(rest, &append(new_state.run, Events.user_message(%{"content" => &1, "step" => 0})))
        {:ok, _} = Runs.update_run(ended, %{superseded_by_run_id: successor_id})
        %{new_state | interjections: rest}

      {:error, :busy} ->
        Norns.Repo.rollback("another run is active in the conversation")
    end
  end

  defp superseded_event(state, policy, successor_id) do
    payload = %{"input_policy" => Atom.to_string(policy), "step" => state.step}
    payload = if successor_id, do: Map.put(payload, "superseded_by_run_id", successor_id), else: payload
    {:ok, event} = Events.run_superseded(payload)
    event
  end

  defp end_superseded!(run, event, attrs) do
    case Runs.end_run(run, event, attrs) do
      {:ok, ended} -> ended
      {:error, :ended} -> Norns.Repo.rollback("run already ended")
      {:error, reason} -> Norns.Repo.rollback(reason)
    end
  end

  # After the commit: what cannot be undone, then what is announced.
  defp after_supersede(old_state, new_state, announced, policy, successor_id, opts) do
    cancel_timer(old_state.task_timer)
    Norns.Workers.TaskQueue.drop(old_state.account_id, self())
    Enum.each(announced, &broadcast(old_state, :tool_result, &1))

    old_run = Runs.get_run!(old_state.run.id)
    broadcast(%{old_state | run: old_run}, :superseded, %{superseded_by_run_id: successor_id, input_policy: policy})

    case policy do
      :interrupt ->
        {:ok, old_run.id, %{new_state | status: :idle}, nil}

      :steer ->
        broadcast(new_state, :agent_started, %{run_id: successor_id})

        case debounce_ms(new_state, opts) do
          0 -> {:ok, successor_id, new_state, {:continue, :llm_loop}}
          ms -> {:ok, successor_id, begin_debounce(new_state, ms), nil}
        end
    end
  end

  # `settle_open_tool_calls/2` without its broadcasts, which wait for the
  # commit: the results are logged and in the history, and the payloads to
  # announce are returned.
  defp settle_quietly(state, reason) do
    in_hand = results_in_hand(state)

    {results, announced} =
      state.messages
      |> open_tool_calls()
      |> Enum.map_reduce([], fn tc, announced ->
        case Map.get(in_hand, tc["id"]) do
          nil ->
            extra = %{"kind" => "unanswered", "data" => %{}}
            record_tool_health(state, tc["id"], tc["name"], "error", reason, nil)

            append(state.run, Events.tool_result(Map.merge(%{
              "tool_call_id" => tc["id"],
              "name" => tc["name"],
              "content" => reason,
              "is_error" => true,
              "step" => state.step
            }, extra)))

            result =
              %{role: "tool", tool_call_id: tc["id"], name: tc["name"], content: reason, is_error: true}
              |> Map.merge(atomize(extra))

            {result, announced ++ [Map.merge(%{tool_call_id: tc["id"], name: tc["name"], content: reason}, atomize(extra))]}

          result ->
            {result, announced}
        end
      end)

    {%{state | messages: state.messages ++ results}, announced}
  end

  # Only a run this process still holds in the database can be superseded:
  # one finished behind its back (an orphan cancel) is left to fail over to
  # queue. Tests can force the failure.
  defp supersede_allowed(%{run: run} = state) do
    case maybe_invoke_test_hook(state, :supersede, %{run_id: run.id}) do
      {:fail, reason} ->
        {:error, reason}

      _ ->
        cond do
          (status = Runs.get_run!(run.id).status) not in ["running", "waiting"] ->
            {:error, "run is already #{status}"}

          # Checked here, before the supersede changes anything, as well as
          # by the handover's insert (`supersede/4`).
          adoptable(state) != :none ->
            {:error, "another run is active in the conversation"}

          true ->
            :ok
        end
    end
  end

  # A worker that never answers would leave its entry forever.
  defp prune_abandoned(abandoned) when map_size(abandoned) >= 32, do: %{}
  defp prune_abandoned(abandoned), do: abandoned

  defp abandon_llm_task(%{pending_llm_task: nil} = state, _reason), do: state

  # Kept with the call: what the run asked for, so a late answer is priced
  # by the model it was sent to even if the worker does not say and the
  # definition has changed since (`served_model/2` for a live answer).
  defp abandon_llm_task(%{pending_llm_task: task_id, run: %{id: run_id}} = state, reason) do
    entry = %{
      run_id: run_id,
      step: state.step,
      reason: reason,
      model: state.subagent_def.model,
      compaction: not is_nil(state.pending_compaction)
    }

    abandoned = state.abandoned_llm |> prune_abandoned() |> Map.put(task_id, entry)
    %{state | abandoned_llm: abandoned}
  end

  # Logged as an `llm_response` marked `late` (and `superseded`, for a
  # supersede), so cost and budget readers count it and replay leaves it out
  # of the history. Only what it cost is logged: the answer was discarded,
  # and a compaction's answer is a summary of the history, so its words and
  # calls never reach the log, where run views (a public goal page among
  # them) would show them as the model's. When the run is still this
  # process's, its usage goes through the process's counters: they are what
  # the columns are written from, so a late call added to the row behind
  # their back would be overwritten by the run's next call.
  defp record_abandoned_llm(state, %{run_id: run_id} = entry, {:ok, %{} = resp}) do
    payload = LateUsage.payload(entry, resp)
    usage = payload["usage"]

    case state.run do
      %{id: ^run_id} = run ->
        append(run, Events.llm_response(payload))
        add_usage(state, usage["input_tokens"], usage["output_tokens"])

      _ ->
        LateUsage.record_on_row(run_id, payload)
        state
    end
  end

  defp record_abandoned_llm(state, _entry, _result), do: state

  # Before an LLM call the history ends on a user message or on a complete
  # set of tool results, so a person's words can follow either. Replay folds
  # at the same point: the next `llm_request` after a `user_message`.
  defp fold_interjections(%{interjections: []} = state), do: state

  defp fold_interjections(state) do
    said = Enum.map(state.interjections, &%{role: "user", content: &1})
    %{state | messages: state.messages ++ said, interjections: []}
  end

  defp start_run(state, content, opts) do
    context = Keyword.get(opts, :context)
    gard_id = Keyword.get(opts, :gard_id)
    state = load_conversation_state(state)
    {state, rollover} = maybe_roll_over(state)
    messages = messages_for_new_run(state, content, context)

    input = %{"user_message" => content}
    input = if context, do: Map.put(input, "context", context), else: input

    input =
      case Keyword.get(opts, :supersedes_run_id) do
        nil -> input
        id -> Map.put(input, "supersedes_run_id", id)
      end

    Runs.create_run(
      %{
        subagent_id: state.subagent_id,
        account_id: state.account_id,
        conversation_id: state.conversation && state.conversation.id,
        trigger_type: Keyword.get(opts, :trigger_type, "message"),
        input: input,
        status: "pending",
        parent_run_id: Keyword.get(opts, :parent_run_id),
        depth: Keyword.get(opts, :depth, 0),
        gard_id: gard_id,
        origin: Keyword.get(opts, :origin, %{}),
        origin_run_id: get_in(Keyword.get(opts, :origin, %{}), ["run_id"]),
        caller: caller_for(Keyword.get(opts, :origin, %{})),
        group_id: Keyword.get(opts, :group_id)
      },
      id: Keyword.get(opts, :run_id)
    )
    |> case do
      {:ok, run} ->
        {:ok, begin_run(state, run, messages, rollover, gard_id, opts)}

      {:error, changeset} ->
        if Norns.Runs.ActiveRuns.conflict?(changeset) do
          Logger.warning("Conversation #{state.conversation_key}: refused a second active run")
          {:error, :busy}
        else
          raise Ecto.InvalidChangesetError, action: :insert, changeset: changeset
        end
    end
  end

  defp begin_run(state, run, messages, rollover, gard_id, opts) do
    # A new run: no one else can know of it yet, but the claim is what an
    # orphan end checks (`Runs.Cancel.end_orphan/3`).
    :ok = Norns.Subagents.Registry.claim_run(run.id)
    append(run, Events.run_started())
    if rollover, do: append(run, Events.context_rolled_over(rollover))
    {:ok, run} = Runs.update_run(run, %{status: "running"})

    # Token counts are per run: the process outlives its runs, so a
    # conversation's earlier runs must not be added to this one's.
    state = %{state | run: run, messages: messages, step: 0, retry_count: 0, status: :running, gard_id: gard_id, resume_action: nil, input_tokens: 0, output_tokens: 0}

    if Keyword.get(opts, :announce, true), do: broadcast(state, :agent_started, %{run_id: run.id})
    state
  end

  # Whether the conversation has a run this process should take up: one
  # active run it does not hold. More than one is never chosen between
  # here (`Norns.Runs.ActiveRuns` reports them).
  defp adoptable(%{conversation: %{id: conversation_id}} = state) do
    held = state.run && state.run.id

    case Runs.active_run_ids(conversation_id) -- [held] do
      [] ->
        :none

      # The same gate a resume by id passes (`Recovery.gate/1`): a run of a
      # paused Agent or an archived subagent is not taken up, and nothing
      # starts beside it either.
      [id] ->
        case Norns.Subagents.Recovery.gate(id) do
          :ok -> {:one, id}
          {:error, reason} -> {:gated, id, reason}
        end

      ids ->
        Logger.error("Conversation #{conversation_id} has #{length(ids)} active runs (#{Enum.join(ids, ", ")}); see Norns.Release.audit_active_runs/0")
        {:many, ids}
    end
  end

  defp adoptable(_state), do: :none

  # Stamped here, from the origin core built, so no caller of send_message
  # can claim one. A run the origin names (launch, tool call, retry, fork)
  # lends its own caller.
  defp caller_for(origin) do
    parent =
      case origin["run_id"] || origin["scheduled_by_run_id"] do
        id when is_integer(id) -> Runs.get_run(id)
        _ -> nil
      end

    Norns.Runs.Caller.from_origin(origin, parent)
  end

  # A run that fails mid-step (cancelled, a tool task timed out) would persist
  # the assistant's tool calls with nothing after them, and the provider
  # refuses that history on the conversation's next turn: every tool_use
  # needs its tool_result. Settle them before the failure is written: the
  # results already in hand, and an error result for each call still open.
  defp settle_open_tool_calls(state, reason) do
    case open_tool_calls(state.messages) do
      [] ->
        state

      open ->
        in_hand = results_in_hand(state)

        results =
          Enum.map(open, fn tc ->
            Map.get(in_hand, tc["id"]) ||
              make_tool_result(state, tc, tc["name"], reason, true, %{"kind" => "unanswered", "data" => %{}})
          end)

        %{state | messages: state.messages ++ results}
    end
  end

  # `settle_open_tool_calls/2` for a run whose log has already ended: the
  # same results, in the history only.
  defp pair_open_tool_calls(state, reason) do
    results =
      for tc <- open_tool_calls(state.messages) do
        %{role: "tool", tool_call_id: tc["id"], name: tc["name"], content: reason, kind: "unanswered", data: %{}, is_error: true}
      end

    %{state | messages: state.messages ++ results}
  end

  # `send_after` takes at most 2^32 - 1 ms; past that it raises.
  @max_wait_seconds div(4_294_967_295, 1000)

  # The model's argument, not ours: `send_after` and the event's integer
  # field take only a whole count in 0..@max_wait_seconds, and anything else
  # crashed the process. Coerce what reads as a number, clamp it into range,
  # and treat the rest as no wait at all.
  defp wait_seconds(seconds) when is_integer(seconds), do: seconds |> max(0) |> min(@max_wait_seconds)
  defp wait_seconds(seconds) when is_float(seconds), do: wait_seconds(ceil(seconds))

  defp wait_seconds(seconds) when is_binary(seconds) do
    case Integer.parse(String.trim(seconds)) do
      {n, _rest} -> wait_seconds(n)
      :error -> 0
    end
  end

  defp wait_seconds(_seconds), do: 0

  defp wait_remaining(seconds, nil), do: seconds

  defp wait_remaining(seconds, %DateTime{} = started_at) do
    elapsed = DateTime.diff(DateTime.utc_now(), started_at, :second)
    max(seconds - elapsed, 0)
  end

  # The last assistant turn's tool calls that no tool message after it answers.
  defp open_tool_calls(messages) do
    {after_assistant, from_assistant} =
      messages |> Enum.reverse() |> Enum.split_while(&(&1.role != "assistant"))

    case from_assistant do
      [%{tool_calls: calls} | _] when is_list(calls) and calls != [] ->
        answered = for %{role: "tool"} = m <- after_assistant, into: MapSet.new(), do: m[:tool_call_id]
        Enum.reject(calls, &MapSet.member?(answered, &1["id"]))

      _ ->
        []
    end
  end

  defp results_in_hand(%{status: :awaiting_tools, pending_tool_tasks: %{results: results}}) when is_map(results),
    do: results

  defp results_in_hand(%{status: :waiting, pending_human: %{pending_results: results}}) when is_list(results),
    do: Map.new(results, &{&1.tool_call_id, &1})

  defp results_in_hand(%{status: :waiting_timer, pending_wait: %{pending_results: results}}) when is_list(results),
    do: Map.new(results, &{&1.tool_call_id, &1})

  defp results_in_hand(_state), do: %{}

  defp maybe_checkpoint(state, context) do
    should_checkpoint =
      case state.subagent_def.checkpoint_policy do
        :every_step -> true
        :on_tool_call -> context == :tool_result
        :manual -> false
      end

    if should_checkpoint do
      maybe_invoke_test_hook(state, :before_checkpoint_write, %{context: context, step: state.step})

      # A marker, not a snapshot. The history at this point is the opening
      # history plus the events before it, which is how replay rebuilds it
      # (`Replay`); a copy of the whole list here grew a run's storage with
      # the square of its length and saved no read, since replay loads every
      # event of the run regardless. The summary rides along so a resume
      # after compaction finds it even if `context_compacted` is the event
      # that did not land.
      append(
        state.run,
        Events.checkpoint_saved(
          %{"step" => state.step, "message_count" => length(state.messages)}
          |> Messages.maybe_put("summary", state.summary)
        )
      )
    end

    state
  end

  defp conversation_summary(%{summary: summary}) when summary not in [nil, ""], do: summary
  defp conversation_summary(_state), do: nil

  defp load_conversation_state(state) do
    if state.conversation do
      state
    else
      {:ok, conversation} =
        Conversations.find_or_create_conversation(
          state.subagent_id,
          state.account_id,
          state.conversation_key
        )

      # A process that served the last turn still holds its input count, and
      # compacts before the next call when it is over `compact_at`. A fresh
      # one (after an idle stop or a restart) reads the same number from the
      # conversation. After a rollover or a compaction that is the saved
      # history's size estimate, not the count from before it.
      %{
        state
        | conversation: conversation,
          messages: Messages.normalize(conversation.messages),
          summary: conversation.summary,
          last_input_tokens: state.last_input_tokens || positive(conversation.token_estimate)
      }
    end
  end

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil

  # -- Rollover --
  #
  # A subagent working on a goal keeps one standing conversation for weeks:
  # its timer, its children's results and its owner's replies all land there.
  # Compaction folds history inside a run; it does not stop a thread from
  # carrying weeks of it into every step of every run. So when a run starts
  # and the history it would carry is estimated at the goal's `rollover_at`
  # tokens or more, the run starts over: the goal and its status note (in
  # the envelope) carry what matters, plus the last few messages, from a
  # user turn, so a reply to a question still has the question. The older
  # turns stay in the run log, where the history tools find them.
  @rollover_keep 6

  defp maybe_roll_over(%{messages: messages} = state) when messages != [] do
    with %{rollover_at: at} when is_integer(at) and at > 0 <- Norns.Goals.active_goal(state.subagent_id),
         tokens when tokens >= at <- context_size(state),
         kept = rollover_tail(messages),
         dropped when dropped > 0 or state.summary != nil <- length(messages) - length(kept) do
      # The counts from before describe history that is gone: compaction
      # must wait for the next call's own.
      state = persist_conversation_messages(%{state | messages: kept, summary: nil, context_tokens: nil, last_input_tokens: nil})
      {state, %{"dropped" => dropped, "kept" => length(kept), "tokens" => tokens, "rollover_at" => at}}
    else
      _ -> {state, nil}
    end
  end

  defp maybe_roll_over(state), do: {state, nil}

  # What the next call would carry: the provider's count for the last call in
  # this conversation (system prompt, tools and summary included), or a guess
  # from the messages when there is none, whichever is larger. The guess
  # alone runs low: the 12-22 vuln-lead thread guessed 10k and sent 76k.
  defp context_size(state) do
    counted = state.context_tokens || (state.conversation && state.conversation.token_estimate) || 0
    max(counted, Conversations.estimate_tokens(state.messages) + summary_tokens(state.summary))
  end

  defp summary_tokens(nil), do: 0
  defp summary_tokens(summary), do: summary |> Jason.encode!() |> byte_size() |> div(4)

  # The last @rollover_keep messages, starting at a person's (or a
  # trigger's) turn: never a tool result whose call was dropped.
  defp rollover_tail(messages) do
    start = max(length(messages) - @rollover_keep, 0)

    messages
    |> Enum.drop(start)
    |> Enum.drop_while(&(not plain_user_turn?(&1)))
  end

  defp plain_user_turn?(%{role: "user", content: content}) when is_binary(content), do: true
  defp plain_user_turn?(%{role: "user", content: content}) when is_list(content),
    do: not Enum.any?(content, &match?(%{"type" => "tool_result"}, &1))
  defp plain_user_turn?(%{role: "user"}), do: true
  defp plain_user_turn?(_), do: false

  defp messages_for_new_run(%{messages: messages}, content, context) do
    context_messages = Messages.from_context(context)
    messages ++ context_messages ++ [%{role: "user", content: content}]
  end

  defp persist_conversation_messages(%{conversation: conversation} = state)
       when not is_nil(conversation) do
    messages = stamp_run_id(state.messages, state.run && state.run.id)

    attrs = %{messages: messages, summary: Content.to_column(state.summary)}
    attrs = if state.context_tokens, do: Map.put(attrs, :token_estimate, state.context_tokens), else: attrs
    {:ok, conversation} = Conversations.update_conversation(conversation, attrs)

    # Kept in state too: a conversation-mode process stays alive between
    # runs, and an unstamped list here would be restamped by the next run.
    %{state | conversation: conversation, messages: messages}
  end

  defp persist_conversation_messages(state), do: state

  # Which run each turn belongs to. Envelope, not content — we neither read
  # nor write what the message says — and it is what lets a client that was
  # not watching draw the same run boundaries as one that was. Turns carried
  # over from earlier runs keep the id they were stamped with.
  defp stamp_run_id(messages, nil), do: messages

  defp stamp_run_id(messages, run_id) do
    Enum.map(messages, fn
      %{run_id: existing} = message when not is_nil(existing) -> message
      message -> Map.put(message, :run_id, run_id)
    end)
  end

  defp apply_context_strategy(%{subagent_def: %{context_strategy: :sliding_window}} = state),
    do: ContextWindow.apply(state.messages, state.subagent_def.context_window)

  defp apply_context_strategy(%{messages: messages}), do: messages

  # `run_id` identifies *which* run of this subagent emitted the event. A parent
  # awaiting two concurrent launches of the same child subagent can only tell the
  # results apart by run, and the topic is per-subagent.
  defp broadcast(state, event, payload) do
    payload =
      payload
      |> Map.put(:subagent_id, state.subagent_id)
      |> Map.put(:run_id, state.run && state.run.id)

    Phoenix.PubSub.broadcast(Norns.PubSub, "agent:#{state.subagent_id}", {event, payload})
    Norns.Runs.broadcast_activity(state.run, event)

    # Run webhooks hear the same moments the channel does, from the same
    # call, so there is no second account of what a run is doing.
    Norns.Runs.RunWebhooks.notify(state.account_id, state.run, event, payload)

    # A run that came in through a connection answers there.
    Norns.Connections.Outbound.notify(state.account_id, state.run, event, payload)
  end

  # Each task says what it is, set where it was dispatched. This used to be a
  # join between `tasks` (keyed by task id) and `pending_subagents` (keyed by
  # child run id) agreeing on a string each derived separately — and when they
  # disagreed it failed closed, killing a live run with "worker may have
  # disconnected" and leaving nothing in the log to say which side was wrong.
  defp waiting_only_on_subagents?(%{pending_tool_tasks: %{tasks: tasks}}) when map_size(tasks) > 0 do
    Enum.all?(Map.values(tasks), &match?({:subagent, _}, &1))
  end

  defp waiting_only_on_subagents?(_state), do: false

  # Asked of the log, not of this process's memory, so it still answers when
  # the two have drifted apart.
  defp live_child_run?(%{run: %{id: run_id}}) when is_integer(run_id), do: Runs.live_children?(run_id)
  defp live_child_run?(_state), do: false

  # Keyed by child *run* id, not child subagent id: one parent step can launch the
  # same subagent twice, and after a crash an abandoned child can still be alive
  # and broadcasting on the same topic.
  #
  # Resolving twice is expected rather than exceptional — a reattached child
  # may be read as terminal from the database and then also broadcast its
  # completion. The first resolution removes the pending entry, so the second
  # finds nothing and is dropped.
  defp resolve_subagent(state, child_run_id, build_result) do
    case Map.pop(state.pending_subagents, child_run_id) do
      {nil, _pending} ->
        state

      {%{task_id: task_id} = entry, remaining} ->
        case entry do
          %{ask: %{timer: ref}} -> cancel_timer(ref)
          _ -> :ok
        end

        send(self(), {:task_result, task_id, build_result.(entry)})
        %{state | pending_subagents: remaining}
    end
  end

  defp append(run, {:ok, event}), do: Runs.append_event(run, event)
  defp append(_run, {:error, reason}), do: {:error, reason}

  # Why an append was refused, without the payload a changeset carries.
  defp append_error(%Ecto.Changeset{errors: errors}), do: inspect(errors)
  defp append_error(reason), do: inspect(reason)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp maybe_invoke_test_hook(%{test_pid: nil}, _hook, _payload), do: :ok

  defp maybe_invoke_test_hook(%{test_pid: test_pid}, hook, payload) do
    send(test_pid, {:runtime_hook, hook, payload})

    receive do
      {:runtime_hook_reply, ^hook, :crash} -> exit({:test_crash, hook})
      {:runtime_hook_reply, ^hook, {:fail, reason}} -> {:fail, reason}
    after
      100 -> :ok
    end
  end

  defp opt_in_hook(state, hook, payload) do
    if hook in Map.get(state, :test_hooks, []), do: maybe_invoke_test_hook(state, hook, payload), else: :ok
  end
end
