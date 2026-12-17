defmodule Norns.Subagents.ProcessGardTest do
  use Norns.DataCase, async: false

  alias Norns.{Gards, Runs}
  alias Norns.Subagents.Process, as: SubagentProcess
  alias Norns.Subagents.Registry, as: SubagentRegistry
  alias Norns.TestWorker.LLM
  alias Norns.Runtime.Events
  alias Norns.TestWorker.Tool

  setup do
    account = create_account()
    subagent = create_subagent(account)
    {:ok, gard} = Gards.create_gard(%{account_id: account.id, name: "workspace"})
    :ok = Gards.claim(account.id, gard.id, gard.claim_token)

    %{account: account, subagent: subagent, gard: gard}
  end

  defp tool(name, result) do
    %Tool{
      name: name,
      description: name,
      input_schema: %{},
      handler: fn _ -> {:ok, result} end
    }
  end

  defp start_worker(account, opts) do
    {:ok, pid} = Norns.TestWorker.start_link(Keyword.merge([account: account.id, name: nil, capabilities: [:tools]], opts))

    # The worker can be shutting down on its own as the test ends (its
    # socket's owner is gone), so a stop racing that exit is not a failure.
    on_exit(fn ->
      try do
        try do GenServer.stop(pid) catch :exit, _ -> :ok end
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  defp wait_for(event, timeout \\ 5000) do
    receive do
      {^event, payload} -> payload
    after
      timeout -> flunk("Did not receive #{event} within #{timeout}ms")
    end
  end

  test "a gard-bound run uses its gard's tools and the no-gard workers' tools, each on its own worker",
       %{account: account, subagent: subagent, gard: gard} do
    # Gard workers are LLM-capable, like a real gard deployment: LLM
    # dispatch is gard-strict, so the gard's own worker serves its runs.
    # The no-gard worker is an account-wide service — Fulla's confirm cards,
    # timers and people tools — that a run in a gard still needs to reach.
    # Both serve `read_file`; the gard's copy is the one the run must get.
    start_worker(account,
      worker_id: "gard-worker",
      gard: gard.id,
      capabilities: [:llm, :tools],
      tools: [tool("read_file", "gard file contents")]
    )

    start_worker(account,
      worker_id: "plain-worker",
      tools: [tool("read_file", "plain file contents"), tool("send_card", "card sent")]
    )

    {:ok, other_gard} = Gards.create_gard(%{account_id: account.id, name: "elsewhere"})
    start_worker(account, worker_id: "other-gard-worker", gard: other_gard.id, tools: [tool("other_tool", "x")])

    LLM.set_responses([
      %{
        content: [
          %{"type" => "tool_use", "id" => "call_1", "name" => "read_file", "input" => %{"path" => "x"}},
          %{"type" => "tool_use", "id" => "call_2", "name" => "send_card", "input" => %{}}
        ],
        stop_reason: "tool_use"
      },
      %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    {:ok, run_id} =
      SubagentRegistry.send_message(account.id, subagent.id, "read the file", gard_id: gard.id)

    wait_for(:completed)

    run = Runs.get_run!(run_id)
    assert run.gard_id == gard.id

    events = Runs.list_events(run.id)

    request = Enum.find(events, &(&1.event_type == "llm_request"))
    assert "read_file" in request.payload["tools"]
    assert "send_card" in request.payload["tools"]
    refute "other_tool" in request.payload["tools"]

    results = events |> Enum.filter(&(&1.event_type == "tool_result")) |> Map.new(&{&1.payload["name"], &1.payload["content"]})
    assert results == %{"read_file" => "gard file contents", "send_card" => "card sent"}
  end

  test "a no-gard run sees only no-gard tools", %{account: account, subagent: subagent, gard: gard} do
    start_worker(account, worker_id: "gard-worker", gard: gard.id, tools: [tool("read_file", "x")])
    start_worker(account, worker_id: "plain-worker", tools: [tool("plain_tool", "plain result")])

    LLM.set_responses([
      %{content: [%{"type" => "text", "text" => "done"}], stop_reason: "end_turn"}
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")
    {:ok, run_id} = SubagentRegistry.send_message(account.id, subagent.id, "hello")
    wait_for(:completed)

    request = Enum.find(Runs.list_events(run_id), &(&1.event_type == "llm_request"))
    assert "plain_tool" in request.payload["tools"]
    refute "read_file" in request.payload["tools"]
  end

  test "a resumed run keeps its gard affinity", %{account: account, subagent: subagent, gard: gard} do
    start_worker(account,
      worker_id: "gard-worker",
      gard: gard.id,
      capabilities: [:llm, :tools],
      tools: [tool("read_file", "x")]
    )

    {:ok, run} =
      Runs.create_run(%{
        account_id: account.id,
        subagent_id: subagent.id,
        trigger_type: "message",
        status: "running",
        input: %{"user_message" => "carry on"},
        gard_id: gard.id
      })

    {:ok, started} = Events.run_started()
    {:ok, _} = Runs.append_event(run, started)

    LLM.set_responses([
      %{content: [%{"type" => "text", "text" => "resumed and done"}], stop_reason: "end_turn"}
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    {:ok, _pid} =
      SubagentProcess.start_link(
        subagent_id: subagent.id,
        account_id: account.id,
        resume_run_id: run.id,
        conversation_key: "resume-test"
      )

    wait_for(:completed)

    request = Enum.find(Runs.list_events(run.id), &(&1.event_type == "llm_request"))
    # The resumed run still advertises its gard's tools — affinity survived.
    assert "read_file" in request.payload["tools"]
  end

  test "a child launched from a gard-bound run inherits the gard", %{account: account, subagent: subagent, gard: gard} do
    child_subagent = create_subagent(account, %{name: "child-#{System.unique_integer([:positive])}"})

    # Parent and child are both gard-bound, so both need the gard's
    # worker for LLM — the no-gard default worker no longer serves them.
    start_worker(account, worker_id: "gard-worker", gard: gard.id, capabilities: [:llm, :tools])

    LLM.set_responses([
      # Parent launches the child
      %{
        content: [
          %{
            "type" => "tool_use",
            "id" => "call_launch",
            "name" => "launch_agent",
            "input" => %{"agent_name" => child_subagent.name, "message" => "do the subtask"}
          }
        ],
        stop_reason: "tool_use"
      },
      # Child completes immediately
      %{content: [%{"type" => "text", "text" => "child done"}], stop_reason: "end_turn"},
      # Parent wraps up
      %{content: [%{"type" => "text", "text" => "parent done"}], stop_reason: "end_turn"}
    ])

    Phoenix.PubSub.subscribe(Norns.PubSub, "agent:#{subagent.id}")

    {:ok, _run_id} =
      SubagentRegistry.send_message(account.id, subagent.id, "delegate this", gard_id: gard.id)

    wait_for(:completed)

    child_run =
      Runs.list_runs(child_subagent.id)
      |> List.first()

    assert child_run != nil
    assert child_run.gard_id == gard.id
  end
end
