defmodule NornsWeb.SharedWorkersTest do
  use NornsWeb.ChannelCase, async: false

  alias NornsWeb.{WorkerSocket, WorkerChannel}
  alias Norns.Agents
  alias Norns.Workers.{TaskQueue, WorkerRegistry}

  @tool [%{"name" => "lookup", "description" => "Look up", "input_schema" => %{}}]
  @llm %{model: "m", system_prompt: "p", messages: [], opts: []}

  setup do
    account = create_account()
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "test-key")
    {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})

    {:ok, pls} = Agents.create_agent(account.id, %{name: "pls"})
    {:ok, demo} = Agents.create_agent(account.id, %{name: "demo-bot", workers: "shared"})

    on_exit(fn ->
      TaskQueue.flush(account.id, "lookup")
      TaskQueue.flush(account.id, "__llm__")
    end)

    %{socket: socket, account: account, pls: pls, demo: demo}
  end

  defp join_shared(socket, worker_id, extra \\ %{}) do
    params = Map.merge(%{"worker_id" => worker_id, "tools" => @tool, "capabilities" => ["llm", "tools"], "agents" => "shared"}, extra)
    subscribe_and_join(socket, WorkerChannel, "worker:lobby", params)
  end

  defp worker(account_id, worker_id) do
    account_id |> WorkerRegistry.connected_workers() |> Enum.find(&(&1.worker_id == worker_id))
  end

  # The registry hears of an Agent's switch by cast.
  defp settle, do: :sys.get_state(WorkerRegistry)

  test "a shared worker serves only the Agents set to shared", %{socket: socket, account: account, pls: pls, demo: demo} do
    {:ok, _, _} = join_shared(socket, "common")
    assert %{agents: agents, shared: true} = worker(account.id, "common")
    assert agents == [demo.id]

    assert [%{name: "lookup"}] = WorkerRegistry.available_tools(account.id, agent: demo.id)
    assert [] = WorkerRegistry.available_tools(account.id, agent: pls.id)

    {:ok, _, %{worker: pid}} = WorkerRegistry.dispatch_llm_task(account.id, @llm, from_pid: self(), agent: demo.id)
    assert is_pid(pid)
    assert_push "llm_task", _, 1_000

    # pls has no worker of its own connected; its work never goes to the
    # shared one.
    {:ok, _, %{worker: other}} = WorkerRegistry.dispatch_llm_task(account.id, @llm, from_pid: self(), agent: pls.id)
    refute other == pid
    {:ok, _} = WorkerRegistry.dispatch_task(account.id, "lookup", %{}, from_pid: self(), agent: pls.id)
    refute_push "llm_task", _, 100
    refute_push "tool_task", _, 50

    WorkerRegistry.unregister_worker(account.id, "common")
  end

  test "a task with no Agent never goes to a shared worker", %{socket: socket, account: account} do
    {:ok, _, _} = join_shared(socket, "common")

    {:ok, _} = WorkerRegistry.dispatch_task(account.id, "lookup", %{}, from_pid: self())
    refute_push "tool_task", _, 100

    WorkerRegistry.unregister_worker(account.id, "common")
  end

  test "switching an Agent to shared hands it queued work, and back stops it",
       %{socket: socket, account: account, pls: pls} do
    {:ok, _, _} = join_shared(socket, "common")

    {:ok, task_id} = WorkerRegistry.dispatch_task(account.id, "lookup", %{}, from_pid: self(), agent: pls.id)
    refute_push "tool_task", _, 50

    {:ok, pls} = Agents.update_agent(account.id, pls.id, %{workers: "shared"})
    settle()
    assert_push "tool_task", %{task_id: ^task_id}, 1_000
    assert pls.id in worker(account.id, "common").agents

    {:ok, _} = Agents.update_agent(account.id, pls.id, %{workers: "own"})
    settle()
    refute pls.id in worker(account.id, "common").agents
    {:ok, _} = WorkerRegistry.dispatch_task(account.id, "lookup", %{}, from_pid: self(), agent: pls.id)
    refute_push "tool_task", _, 100

    WorkerRegistry.unregister_worker(account.id, "common")
  end

  test "an archived Agent drops off", %{socket: socket, account: account, demo: demo} do
    {:ok, _, _} = join_shared(socket, "common")
    :ok = Agents.archive_agent(account.id, demo)
    settle()
    assert worker(account.id, "common").agents == []

    WorkerRegistry.unregister_worker(account.id, "common")
  end

  test "a key over some Agents shares only within them", %{account: account, pls: pls, demo: demo} do
    {:ok, _} = Agents.update_agent(account.id, pls.id, %{workers: "shared"})

    {:ok, key} = Norns.Accounts.create_api_key(account.id, %{name: "k", scope: %{"kind" => "api", "agents" => [pls.id]}})
    {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})

    {:ok, _, _} = join_shared(socket, "narrow")
    assert worker(account.id, "narrow").agents == [pls.id]
    refute demo.id in worker(account.id, "narrow").agents

    WorkerRegistry.unregister_worker(account.id, "narrow")
  end

  test "a shared worker cannot hold connections", %{socket: socket} do
    assert {:error, %{reason: "shared_worker_no_connectors"}} =
             join_shared(socket, "common", %{"connectors" => [%{"name" => "slack"}]})
  end

  test "workers must be own or shared", %{account: account} do
    assert {:error, changeset} = Agents.create_agent(account.id, %{name: "x", workers: "everyone"})
    assert Keyword.has_key?(changeset.errors, :workers)
    assert {:ok, %{workers: "own"}} = Agents.create_agent(account.id, %{name: "y"})
  end

  # The account-wide list (a tools page, an agent builder's catalog) shows a
  # shared worker's tools; a run with no agent still can't reach them.
  test "the account-wide tool list includes shared workers' tools", %{socket: socket, account: account, demo: demo} do
    {:ok, _, _} = join_shared(socket, "common")

    assert [%{name: "lookup"}] = WorkerRegistry.available_tools(account.id)
    assert "lookup" in Enum.map(Norns.Tools.Catalog.for_account(account.id), & &1.name)
    assert [%{name: "lookup"}] = WorkerRegistry.available_tools(account.id, agent: demo.id)
    assert [] = WorkerRegistry.available_tools(account.id, agent: nil)

    WorkerRegistry.unregister_worker(account.id, "common")
  end
end
