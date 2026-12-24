defmodule NornsWeb.SocketLogFilterTest do
  # Phoenix logs socket connects and channel joins with their parameters at
  # :info. Those parameters carry keys and claim tokens, so they must come
  # out filtered. Raises the global log level, so not async.
  use NornsWeb.ChannelCase, async: false

  import ExUnit.CaptureLog

  require Logger

  alias NornsWeb.{SubagentSocket, WorkerChannel, WorkerSocket}

  setup do
    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    account = create_account()
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "log-filter")
    %{account: account, key: key}
  end

  # Never put a credential in a failure message: check, then refute a bool.
  defp refute_leak(log, secret) do
    leaked = String.contains?(log, secret)
    refute leaked, "a credential appeared in the log"
  end

  defp canary, do: "canary-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  test "an accepted worker connect logs its parameters without the key", %{key: key} do
    log = capture_log([level: :info], fn -> assert {:ok, _} = connect(WorkerSocket, %{"token" => key.token, "client" => "log-test"}) end)

    assert log =~ "CONNECTED TO NornsWeb.WorkerSocket"
    assert log =~ ~s("token" => "[FILTERED]")
    assert log =~ ~s("client" => "log-test")
    refute_leak(log, key.token)
  end

  test "a refused worker connect logs its parameters without the token" do
    token = canary()
    log = capture_log([level: :info], fn -> assert :error = connect(WorkerSocket, %{"token" => token}) end)

    assert log =~ "REFUSED CONNECTION TO NornsWeb.WorkerSocket"
    assert log =~ "[FILTERED]"
    refute_leak(log, token)
  end

  test "subagent socket connects log without the key", %{key: key} do
    token = canary()

    log =
      capture_log([level: :info], fn ->
        assert {:ok, _} = connect(SubagentSocket, %{"token" => key.token})
        assert :error = connect(SubagentSocket, %{"token" => token})
      end)

    assert log =~ "CONNECTED TO NornsWeb.SubagentSocket"
    assert log =~ "REFUSED CONNECTION TO NornsWeb.SubagentSocket"
    refute_leak(log, key.token)
    refute_leak(log, token)
  end

  test "worker joins log the worker but not the gard's claim token", %{account: account, key: key} do
    {:ok, gard} = Norns.Gards.create_gard(%{account_id: account.id, name: "log-box"})
    {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})
    wrong = canary()

    params = fn worker_id, claim ->
      %{
        "worker_id" => worker_id,
        "capabilities" => ["tools"],
        "tools" => [%{"name" => "t", "description" => "t", "input_schema" => %{}}],
        "gard" => gard.id,
        "claim_token" => claim
      }
    end

    log =
      capture_log([level: :info], fn ->
        assert {:error, _} = subscribe_and_join(socket, WorkerChannel, "worker:lobby", params.("refused-worker", wrong))
        assert {:ok, _, _} = subscribe_and_join(socket, WorkerChannel, "worker:lobby", params.("joined-worker", gard.claim_token))
      end)

    assert log =~ "REFUSED JOIN worker:lobby"
    assert log =~ "JOINED worker:lobby"
    assert log =~ ~s("worker_id" => "joined-worker")
    assert log =~ ~s("claim_token" => "[FILTERED]")
    refute_leak(log, wrong)
    refute_leak(log, gard.claim_token)
  end

  test "the filter is part of the base config, so every environment has it" do
    filter = Application.get_env(:phoenix, :filter_parameters)
    for term <- ["password", "token", "secret"], do: assert(term in filter)
  end
end
