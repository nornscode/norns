defmodule Norns.Workers.WorkerRegistryRealmsTest do
  use ExUnit.Case, async: false

  alias Norns.Workers.{ServerlessWorker, TaskQueue, WorkerRegistry}

  @tools [%{"name" => "search", "description" => "Search", "input_schema" => %{}}]

  setup do
    tenant = 200_000 + System.unique_integer([:positive])

    on_exit(fn ->
      TaskQueue.flush(tenant, "search")
      TaskQueue.flush(tenant, "__llm__")
    end)

    %{tenant: tenant}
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

  defp register(tenant, name, opts) do
    :ok = WorkerRegistry.register_worker(tenant, name, channel(name), @tools, opts)
    on_exit(fn -> WorkerRegistry.unregister_worker(tenant, name) end)
  end

  test "a worker is offered only to the realms it serves", %{tenant: tenant} do
    register(tenant, "fulla-host", realms: [1])

    assert [%{name: "search"}] = WorkerRegistry.available_tools(tenant, realm: 1)
    assert [] = WorkerRegistry.available_tools(tenant, realm: 2)
    # No realm: the tenant-wide view.
    assert [%{name: "search"}] = WorkerRegistry.available_tools(tenant)
  end

  test "a tool call goes only to a worker serving the run's realm", %{tenant: tenant} do
    register(tenant, "realm-1", realms: [1])
    register(tenant, "realm-2", realms: [2])

    for _ <- 1..4 do
      {:ok, _} = WorkerRegistry.dispatch_task(tenant, "search", %{}, from_pid: self(), realm: 2)
    end

    for _ <- 1..4, do: assert_receive({:pushed, "realm-2", {:push_tool_task, _}}, 1_000)
    refute_receive {:pushed, "realm-1", _}, 50
  end

  test "a worker over all realms serves every realm", %{tenant: tenant} do
    register(tenant, "bubbo", realms: :all)

    {:ok, task_id} = WorkerRegistry.dispatch_task(tenant, "search", %{}, from_pid: self(), realm: 42)
    assert_receive {:pushed, "bubbo", {:push_tool_task, %{task_id: ^task_id}}}, 1_000
  end

  test "a queued task waits for a worker of its realm", %{tenant: tenant} do
    {:ok, task_id} = WorkerRegistry.dispatch_task(tenant, "search", %{}, from_pid: self(), realm: 2)

    register(tenant, "wrong-realm", realms: [1])
    refute_receive {:pushed, "wrong-realm", _}, 50

    register(tenant, "right-realm", realms: [2])
    assert_receive {:pushed, "right-realm", {:push_tool_task, %{task_id: ^task_id}}}, 1_000
  end

  test "LLM tasks are realm-scoped too", %{tenant: tenant} do
    register(tenant, "llm-1", realms: [1], capabilities: [:llm])

    # Realm 2 never reaches llm-1 (it may fall to the shared :default pool).
    {:ok, _, _} = WorkerRegistry.dispatch_llm_task(tenant, %{messages: [], model: "m"}, from_pid: self(), realm: 2)
    refute_receive {:pushed, "llm-1", _}, 50

    {:ok, _, %{worker: pid}} = WorkerRegistry.dispatch_llm_task(tenant, %{messages: [], model: "m"}, from_pid: self(), realm: 1)
    assert is_pid(pid)
    assert_receive {:pushed, "llm-1", {:llm_task, _}}, 1_000
  end

  test "a serverless worker's tools are offered only to its realms", %{tenant: tenant} do
    worker = %ServerlessWorker{
      tenant_id: tenant,
      worker_id: "fn-realms",
      wake_url: "http://worker.test/wake",
      secret: "s",
      tools: @tools,
      capabilities: ["tools"],
      enabled: true,
      realm_ids: [1]
    }

    :ok = WorkerRegistry.register_serverless_worker(worker)
    on_exit(fn -> WorkerRegistry.unregister_serverless_worker(tenant, "fn-realms") end)

    assert [%{name: "search"}] = WorkerRegistry.available_tools(tenant, realm: 1)
    assert [] = WorkerRegistry.available_tools(tenant, realm: 2)
    assert [%{realms: [1]}] = WorkerRegistry.serverless_workers(tenant)
  end
end
