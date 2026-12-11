defmodule Norns.Workers.WorkerRegistryAgentsTest do
  use ExUnit.Case, async: false

  alias Norns.Workers.{ServerlessWorker, TaskQueue, WorkerRegistry}

  @tools [%{"name" => "search", "description" => "Search", "input_schema" => %{}}]

  setup do
    account = 200_000 + System.unique_integer([:positive])

    on_exit(fn ->
      TaskQueue.flush(account, "search")
      TaskQueue.flush(account, "__llm__")
    end)

    %{account: account}
  end

  defp channel(name) do
    test_pid = self()

    spawn_link(fn ->
      Stream.repeatedly(fn ->
        receive do
          msg -> send(test_pid, {:pushed, name, msg})
        end
      end)
      |> Stream.run()
    end)
  end

  defp register(account, name, opts) do
    :ok = WorkerRegistry.register_worker(account, name, channel(name), @tools, opts)
    on_exit(fn -> WorkerRegistry.unregister_worker(account, name) end)
  end

  test "a worker is offered only to the realms it serves", %{account: account} do
    register(account, "fulla-host", agents: [1])

    assert [%{name: "search"}] = WorkerRegistry.available_tools(account, agent: 1)
    assert [] = WorkerRegistry.available_tools(account, agent: 2)
    # No agent: the account-wide view.
    assert [%{name: "search"}] = WorkerRegistry.available_tools(account)
  end

  test "a tool call goes only to a worker serving the run's realm", %{account: account} do
    register(account, "realm-1", agents: [1])
    register(account, "realm-2", agents: [2])

    for _ <- 1..4 do
      {:ok, _} = WorkerRegistry.dispatch_task(account, "search", %{}, from_pid: self(), agent: 2)
    end

    for _ <- 1..4, do: assert_receive({:pushed, "realm-2", {:push_tool_task, _}}, 1_000)
    refute_receive {:pushed, "realm-1", _}, 50
  end

  test "a worker over all realms serves every realm", %{account: account} do
    register(account, "bubbo", agents: :all)

    {:ok, task_id} = WorkerRegistry.dispatch_task(account, "search", %{}, from_pid: self(), agent: 42)
    assert_receive {:pushed, "bubbo", {:push_tool_task, %{task_id: ^task_id}}}, 1_000
  end

  test "a queued task waits for a worker of its realm", %{account: account} do
    {:ok, task_id} = WorkerRegistry.dispatch_task(account, "search", %{}, from_pid: self(), agent: 2)

    register(account, "wrong-realm", agents: [1])
    refute_receive {:pushed, "wrong-realm", _}, 50

    register(account, "right-realm", agents: [2])
    assert_receive {:pushed, "right-realm", {:push_tool_task, %{task_id: ^task_id}}}, 1_000
  end

  test "LLM tasks are realm-scoped too", %{account: account} do
    register(account, "llm-1", agents: [1], capabilities: [:llm])

    # Agent 2 never reaches llm-1 (it may fall to the shared :default pool).
    {:ok, _, _} = WorkerRegistry.dispatch_llm_task(account, %{messages: [], model: "m"}, from_pid: self(), agent: 2)
    refute_receive {:pushed, "llm-1", _}, 50

    {:ok, _, %{worker: pid}} = WorkerRegistry.dispatch_llm_task(account, %{messages: [], model: "m"}, from_pid: self(), agent: 1)
    assert is_pid(pid)
    assert_receive {:pushed, "llm-1", {:llm_task, _}}, 1_000
  end

  test "a serverless worker's tools are offered only to its realms", %{account: account} do
    worker = %ServerlessWorker{
      account_id: account,
      worker_id: "fn-realms",
      wake_url: "http://worker.test/wake",
      secret: "s",
      tools: @tools,
      capabilities: ["tools"],
      enabled: true,
      agent_ids: [1]
    }

    :ok = WorkerRegistry.register_serverless_worker(worker)
    on_exit(fn -> WorkerRegistry.unregister_serverless_worker(account, "fn-realms") end)

    assert [%{name: "search"}] = WorkerRegistry.available_tools(account, agent: 1)
    assert [] = WorkerRegistry.available_tools(account, agent: 2)
    assert [%{agents: [1]}] = WorkerRegistry.serverless_workers(account)
  end
end
