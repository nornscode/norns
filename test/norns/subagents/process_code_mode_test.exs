defmodule Norns.Subagents.ProcessCodeModeTest do
  @moduledoc """
  Code mode (`Norns.Tools.Code`): run_code goes to a code worker, each call
  the program makes runs through core as an ordinary tool call, and the
  program is sent back with the journal until it finishes.
  """

  use Norns.DataCase, async: false

  alias Norns.Runs
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.TestWorker.LLM
  alias Norns.TestWorker.Tool
  alias Norns.Workers.WorkerRegistry

  # A code worker for tests. The "program" is JSON: a list of steps, each a
  # list of calls (more than one is a gather). Like the real worker it
  # replays: calls the journal answers are skipped, and it pauses at the
  # first step with an unanswered call. Finished, it returns every result.
  defmodule CodeWorker do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      WorkerRegistry.register_worker(
        Keyword.fetch!(opts, :account),
        "code-worker",
        self(),
        [%{"name" => "run_code", "description" => "Runs code.", "input_schema" => %{"type" => "object"}, "pack" => "code"}],
        capabilities: [:tools]
      )

      {:ok, %{observer: Keyword.get(opts, :observer)}}
    end

    @impl true
    def handle_info({:push_tool_task, task}, state) do
      if state.observer, do: send(state.observer, {:code_task, task.input})
      WorkerRegistry.deliver_result(task.task_id, run(task.input))
      {:noreply, state}
    end

    def handle_info(_msg, state), do: {:noreply, state}

    defp run(%{"code" => code, "journal" => journal}) do
      steps = Jason.decode!(code)
      answered = Map.new(journal, &{&1["seq"], &1})

      {numbered, _} =
        Enum.map_reduce(steps, 1, fn step, seq ->
          {Enum.with_index(step, fn call, i -> Map.put(call, "seq", seq + i) end), seq + length(step)}
        end)

      case Enum.find(numbered, fn step -> Enum.any?(step, &(not Map.has_key?(answered, &1["seq"]))) end) do
        nil ->
          text =
            numbered
            |> List.flatten()
            |> Enum.map_join("; ", fn %{"seq" => seq} ->
              entry = answered[seq]
              "#{entry["name"]}#{if entry["is_error"], do: " failed", else: ""}: #{entry["result"]}"
            end)

          %{"status" => "ok", "result" => text}

        step ->
          calls =
            step
            |> Enum.reject(&Map.has_key?(answered, &1["seq"]))
            |> Enum.map(&%{"seq" => &1["seq"], "name" => &1["call"], "arguments" => &1["args"] || %{}})

          %{"status" => "paused", "calls" => calls}
      end
    end
  end

  setup do
    account = create_account()

    {:ok, worker} =
      Norns.TestWorker.start_link(account: account.id, name: nil, capabilities: [:tools], tools: tools(), observer: self())

    on_exit(fn -> try do GenServer.stop(worker) catch :exit, _ -> :ok end end)
    %{account: account}
  end

  defp start_code_worker(account) do
    {:ok, pid} = CodeWorker.start_link(account: account.id, observer: self())
    on_exit(fn -> try do GenServer.stop(pid) catch :exit, _ -> :ok end end)
    pid
  end

  defp tools do
    [
      %Tool{
        name: "mail_search",
        pack: "mail",
        description: "Search the inbox.",
        input_schema: %{
          "type" => "object",
          "properties" => %{"query" => %{"type" => "string"}, "limit" => %{"type" => "integer"}},
          "required" => ["query"]
        },
        handler: fn input -> {:ok, "found for #{input["query"]}"} end
      },
      %Tool{
        name: "mail_read",
        pack: "mail",
        description: "Read one message.",
        input_schema: %{"type" => "object", "properties" => %{"id" => %{"type" => "string"}}},
        handler: fn input -> {:ok, "message #{input["id"]}"} end
      },
      %Tool{
        name: "mail_send",
        pack: "mail",
        description: "Send a message.",
        side_effect?: true,
        input_schema: %{"type" => "object", "properties" => %{}},
        handler: fn _ -> {:ok, "sent"} end
      },
      %Tool{
        name: "now",
        description: "The time.",
        input_schema: %{"type" => "object", "properties" => %{}},
        handler: fn _ -> {:ok, "noon"} end
      }
    ]
  end

  defp code_subagent(account, tools \\ %{}) do
    create_subagent(account, %{model_config: %{"tools" => Map.merge(%{"load" => "code", "always_loaded" => ["now"]}, tools)}})
  end

  defp run(account, subagent, responses) do
    LLM.set_responses(responses)

    {:ok, pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id)
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    SubagentProcess.send_message(pid, "go")

    receive do
      {:completed, _} -> :ok
      {:error, _} -> :ok
    after
      5000 -> flunk("run did not complete")
    end

    run = Runs.get_run!(SubagentProcess.get_state(pid).run_id)
    {run, Runs.list_events(run.id)}
  end

  defp done, do: %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}

  defp program(steps),
    do: %{
      content: [%{"type" => "tool_use", "id" => "c1", "name" => "run_code", "input" => %{"code" => Jason.encode!(steps)}}],
      stop_reason: "tool_use"
    }

  defp result(events, id),
    do: Enum.find(events, &(&1.event_type == "tool_result" and &1.payload["tool_call_id"] == id))

  test "load code offers run_code, built-ins and always_loaded, with typed stubs", %{account: account} do
    start_code_worker(account)
    {_run, events} = run(account, code_subagent(account), [done()])

    [request] = Enum.filter(events, &(&1.event_type == "llm_request"))
    offered = request.payload["tools"]

    assert "run_code" in offered
    assert "now" in offered
    assert "wait" in offered
    refute "mail_search" in offered

    [%{opts: opts}] = LLM.calls()
    code = Enum.find(opts[:tools], &(&1["name"] == "run_code"))
    assert code["description"] =~ "def mail_search(*, query: str, limit: int = None) -> Any:"
    assert code["description"] =~ "Search the inbox."
    assert code["description"] =~ "# mail"
    # The worker's own definition never reaches the model.
    refute code["description"] =~ "Runs code."
  end

  test "code true keeps the tools and adds run_code", %{account: account} do
    start_code_worker(account)
    subagent = create_subagent(account, %{model_config: %{"tools" => %{"code" => true}}})
    {_run, events} = run(account, subagent, [done()])

    [request] = Enum.filter(events, &(&1.event_type == "llm_request"))
    assert "run_code" in request.payload["tools"]
    assert "mail_search" in request.payload["tools"]
  end

  test "run_code is not offered without code mode", %{account: account} do
    start_code_worker(account)
    {_run, events} = run(account, create_subagent(account), [done()])

    [request] = Enum.filter(events, &(&1.event_type == "llm_request"))
    refute "run_code" in request.payload["tools"]
  end

  test "a program's calls run through core and the model sees one result", %{account: account} do
    start_code_worker(account)

    steps = [
      [%{"call" => "mail_search", "args" => %{"query" => "invoices"}}],
      [%{"call" => "mail_read", "args" => %{"id" => "a"}}, %{"call" => "mail_read", "args" => %{"id" => "b"}}]
    ]

    {run, events} = run(account, code_subagent(account), [program(steps), done()])
    assert run.status == "completed"

    assert result(events, "c1").payload["content"] ==
             "mail_search: found for invoices; mail_read: message a; mail_read: message b"

    inner = Enum.filter(events, &(&1.event_type == "tool_result" and &1.payload["parent_tool_call_id"] == "c1"))
    assert Enum.map(inner, & &1.payload["tool_call_id"]) |> Enum.sort() == ["c1.1", "c1.2", "c1.3"]

    calls = Enum.filter(events, &(&1.event_type == "tool_call" and &1.payload["parent_tool_call_id"] == "c1"))
    assert Enum.map(calls, & &1.payload["seq"]) |> Enum.sort() == [1, 2, 3]

    # The worker got the program three times, the journal growing each time.
    assert_received {:code_task, %{"journal" => []}}
    assert_received {:code_task, %{"journal" => [%{"seq" => 1, "name" => "mail_search", "result" => "found for invoices"}]}}
    assert_received {:code_task, %{"journal" => [_, _, _], "functions" => functions}}
    assert Enum.map(functions, & &1["name"]) |> Enum.sort() == ["mail_read", "mail_search", "mail_send", "now"]

    # The inner calls went to the tool worker as ordinary tool tasks.
    assert_received {:tool_task, %{tool_name: "mail_search", input: %{"query" => "invoices"}}}

    # The model's next turn has one tool message, run_code's.
    [_, %{messages: messages}] = LLM.calls()
    tool_messages = Enum.filter(messages, &(&1["role"] == "user" and is_list(&1["content"])))
    results = tool_messages |> Enum.flat_map(& &1["content"]) |> Enum.filter(&(&1["type"] == "tool_result"))
    assert Enum.map(results, & &1["tool_use_id"]) == ["c1"]
  end

  test "a side-effecting inner call carries a key from its own id", %{account: account} do
    start_code_worker(account)
    {_run, events} = run(account, code_subagent(account), [program([[%{"call" => "mail_send"}]]), done()])

    call = Enum.find(events, &(&1.event_type == "tool_call" and &1.payload["tool_call_id"] == "c1.1"))
    assert call.payload["side_effect"] == true
    assert is_binary(call.payload["idempotency_key"])
    assert_received {:tool_task, %{tool_name: "mail_send", idempotency_key: key}}
    assert key == call.payload["idempotency_key"]
  end

  test "a call outside the allowlist is refused to the program, which carries on", %{account: account} do
    start_code_worker(account)
    subagent = code_subagent(account, %{"mode" => "allowlist", "allowed_tools" => ["mail_search", "now"]})

    steps = [[%{"call" => "mail_send"}], [%{"call" => "mail_search", "args" => %{"query" => "x"}}]]
    {run, events} = run(account, subagent, [program(steps), done()])

    assert run.status == "completed"
    content = result(events, "c1").payload["content"]
    assert content =~ "mail_send failed: mail_send is not one of the functions this program can call."
    assert content =~ "mail_search: found for x"
    refute_received {:tool_task, %{tool_name: "mail_send"}}
  end

  test "a built-in cannot be called from a program", %{account: account} do
    start_code_worker(account)
    {_run, events} = run(account, code_subagent(account), [program([[%{"call" => "ask_human"}]]), done()])
    assert result(events, "c1").payload["content"] =~ "ask_human cannot be called from a program"
  end

  test "without a code worker, run_code answers with an error", %{account: account} do
    {run, events} = run(account, code_subagent(account), [program([[%{"call" => "now"}]]), done()])
    assert run.status == "completed"
    c1 = result(events, "c1")
    assert c1.payload["is_error"]
    assert c1.payload["content"] =~ "No worker that runs code is connected"
  end

  test "replay leaves a program's calls out of the history and keeps run_code pending", %{account: account} do
    start_code_worker(account)
    steps = [[%{"call" => "mail_search", "args" => %{"query" => "q"}}]]
    {run, _events} = run(account, code_subagent(account), [program(steps), done()])

    %{messages: history} = Norns.Subagents.Replay.history_at(run, 99)
    ids = for m <- history, (m[:role] || m["role"]) == "tool", do: m[:tool_call_id] || m["tool_call_id"]
    assert ids == ["c1"]
  end
  test "a resumed run continues the program from the log", %{account: account} do
    start_code_worker(account)
    subagent = code_subagent(account)

    steps = [[%{"call" => "mail_search", "args" => %{"query" => "q"}}], [%{"call" => "mail_read", "args" => %{"id" => "z"}}]]

    {:ok, run} =
      Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

    Runs.append_event(run, %{event_type: "run_started", source: "system"})
    Runs.append_event(run, %{event_type: "llm_request", source: "system", payload: %{"step" => 1, "message_count" => 1}})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{
        "content" => "",
        "tool_calls" => [%{"id" => "c1", "name" => "run_code", "arguments" => %{"code" => Jason.encode!(steps)}}],
        "finish_reason" => "tool_call",
        "step" => 1
      }
    })

    Runs.append_event(run, %{event_type: "tool_call", source: "system", payload: %{"tool_call_id" => "c1", "name" => "run_code", "arguments" => %{}, "step" => 1}})

    Runs.append_event(run, %{
      event_type: "tool_call",
      source: "system",
      payload: %{"tool_call_id" => "c1.1", "name" => "mail_search", "arguments" => %{"query" => "q"}, "step" => 1, "parent_tool_call_id" => "c1", "seq" => 1}
    })

    Runs.append_event(run, %{
      event_type: "tool_result",
      source: "system",
      payload: %{"tool_call_id" => "c1.1", "name" => "mail_search", "content" => "found earlier", "is_error" => false, "step" => 1, "parent_tool_call_id" => "c1", "seq" => 1}
    })

    LLM.set_responses([done()])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, _pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, resume_run_id: run.id)

    receive do
      {:completed, _} -> :ok
    after
      5000 -> flunk("run did not complete")
    end

    events = Runs.list_events(run.id)
    assert result(events, "c1").payload["content"] == "mail_search: found earlier; mail_read: message z"
    assert_received {:code_task, %{"journal" => [%{"seq" => 1, "result" => "found earlier"}]}}
    refute_received {:tool_task, %{tool_name: "mail_search"}}
    assert_received {:tool_task, %{tool_name: "mail_read"}}
  end

  test "an inner call still out when core went down goes again with the key it was logged with", %{account: account} do
    start_code_worker(account)
    subagent = code_subagent(account)
    steps = [[%{"call" => "mail_read", "args" => %{"id" => "z"}}]]

    {:ok, run} =
      Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

    Runs.append_event(run, %{event_type: "run_started", source: "system"})
    Runs.append_event(run, %{event_type: "llm_request", source: "system", payload: %{"step" => 1, "message_count" => 1}})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{"content" => "", "tool_calls" => [%{"id" => "c1", "name" => "run_code", "arguments" => %{"code" => Jason.encode!(steps)}}], "finish_reason" => "tool_call", "step" => 1}
    })

    Runs.append_event(run, %{event_type: "tool_call", source: "system", payload: %{"tool_call_id" => "c1", "name" => "run_code", "arguments" => %{}, "step" => 1}})

    # Logged with a key when its worker declared it side-effecting; the
    # worker serving it now does not, and must still be asked under that key.
    Runs.append_event(run, %{
      event_type: "tool_call",
      source: "system",
      payload: %{"tool_call_id" => "c1.1", "name" => "mail_read", "arguments" => %{"id" => "z"}, "step" => 1, "parent_tool_call_id" => "c1", "seq" => 1, "side_effect" => true, "idempotency_key" => "recorded-key"}
    })

    LLM.set_responses([done()])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, _pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, resume_run_id: run.id)

    receive do
      {:completed, _} -> :ok
    after
      5000 -> flunk("run did not complete")
    end

    assert_received {:tool_task, %{tool_name: "mail_read", idempotency_key: "recorded-key"}}
    inner = Runs.list_events(run.id) |> Enum.filter(&(&1.event_type == "tool_call" and &1.payload["tool_call_id"] == "c1.1"))
    assert length(inner) == 1
  end
  test "a program that replays a different call at a journaled seq is stopped, not given that seq's key", %{account: account} do
    start_code_worker(account)
    subagent = code_subagent(account)
    # The program now sends where the journal says seq 1 read.
    steps = [[%{"call" => "mail_send"}]]

    {:ok, run} =
      Runs.create_run(%{subagent_id: subagent.id, account_id: account.id, trigger_type: "message", input: %{"user_message" => "go"}, status: "running"})

    Runs.append_event(run, %{event_type: "run_started", source: "system"})
    Runs.append_event(run, %{event_type: "llm_request", source: "system", payload: %{"step" => 1, "message_count" => 1}})

    Runs.append_event(run, %{
      event_type: "llm_response",
      source: "system",
      payload: %{"content" => "", "tool_calls" => [%{"id" => "c1", "name" => "run_code", "arguments" => %{"code" => Jason.encode!(steps)}}], "finish_reason" => "tool_call", "step" => 1}
    })

    Runs.append_event(run, %{event_type: "tool_call", source: "system", payload: %{"tool_call_id" => "c1", "name" => "run_code", "arguments" => %{}, "step" => 1}})

    Runs.append_event(run, %{
      event_type: "tool_call",
      source: "system",
      payload: %{"tool_call_id" => "c1.1", "name" => "mail_read", "arguments" => %{"id" => "z"}, "step" => 1, "parent_tool_call_id" => "c1", "seq" => 1, "side_effect" => true, "idempotency_key" => "read-key"}
    })

    LLM.set_responses([done()])
    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, _pid} = SubagentProcess.start_link(subagent_id: subagent.id, account_id: account.id, resume_run_id: run.id)

    receive do
      {:completed, _} -> :ok
    after
      5000 -> flunk("run did not complete")
    end

    refute_received {:tool_task, %{tool_name: "mail_send"}}
    c1 = result(Runs.list_events(run.id), "c1")
    assert c1.payload["is_error"]
    assert c1.payload["content"] =~ "on record"
  end
end
