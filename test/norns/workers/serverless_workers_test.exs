defmodule Norns.Workers.ServerlessWorkersTest do
  use Norns.DataCase, async: false

  alias Norns.Workers.{ServerlessWorkers, WorkerRegistry}

  @tool %{"name" => "sl_persist", "description" => "Search", "input_schema" => %{}}

  setup do
    account = create_account()
    worker_id = "fn-#{System.unique_integer([:positive])}"

    {:ok, worker} =
      ServerlessWorkers.create_serverless_worker(%{
        account_id: account.id,
        worker_id: worker_id,
        wake_url: "http://worker.test/wake",
        tools: [@tool]
      })

    on_exit(fn -> WorkerRegistry.unregister_serverless_worker(account.id, worker_id) end)

    %{account: account, worker: worker}
  end

  test "a recorded wake survives the registry forgetting the declaration", %{
    account: account,
    worker: worker
  } do
    assert [%{last_woken_at: nil}] = WorkerRegistry.serverless_workers(account.id)

    woken_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    :ok = ServerlessWorkers.mark_woken(account.id, worker.worker_id, woken_at)

    # What a restart does: the in-memory entry is gone, the row is replayed.
    WorkerRegistry.unregister_serverless_worker(account.id, worker.worker_id)
    Process.sleep(20)
    assert [] = WorkerRegistry.serverless_workers(account.id)

    ServerlessWorkers.load_all()
    assert [%{last_woken_at: ^woken_at}] = WorkerRegistry.serverless_workers(account.id)
  end

  test "marking a worker that no longer exists is a no-op", %{account: account} do
    assert :ok = ServerlessWorkers.mark_woken(account.id, "gone", DateTime.utc_now())
  end
end
