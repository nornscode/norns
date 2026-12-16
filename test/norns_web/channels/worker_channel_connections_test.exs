defmodule NornsWeb.WorkerChannelConnectionsTest do
  @moduledoc "A gateway: a worker that joins with connectors and holds connections."
  use NornsWeb.ChannelCase, async: false

  alias NornsWeb.{WorkerSocket, WorkerChannel}
  alias Norns.Connections
  alias Norns.Connections.Gateways

  setup do
    account = create_account()
    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "test-key")
    {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})

    {:ok, slack} =
      Connections.create_connection(
        %{"account_id" => account.id, "name" => "team-slack", "connector" => "slack"},
        %{"bot_token" => "xoxb-1", "app_token" => "xapp-1"}
      )

    %{socket: socket, account: account, slack: slack}
  end

  defp join_gateway(socket, worker_id \\ "gw-1") do
    {:ok, _, socket} =
      subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
        "worker_id" => worker_id,
        "tools" => [],
        "agents" => "all",
        "connectors" => [
          "slack",
          %{"name" => "discord", "title" => "Discord", "secrets" => ["bot_token"]}
        ]
      })

    socket
  end

  test "claims connections it serves and is handed their secrets", %{
    socket: socket,
    account: account,
    slack: slack
  } do
    _socket = join_gateway(socket)

    assert_push("connection_start", %{
      id: id,
      connector: "slack",
      secrets: %{"bot_token" => "xoxb-1"}
    })

    assert id == slack.id
    assert Gateways.owner_worker(slack.id) == "gw-1"

    assert ["discord", "slack"] ==
             account.id |> Gateways.declared() |> Enum.map(& &1["name"]) |> Enum.sort()
  end

  test "takes status, inbound messages and delivery reports", %{socket: socket, slack: slack} do
    socket = join_gateway(socket)
    assert_push("connection_start", _)

    ref =
      push(socket, "connection_status", %{
        "connection_id" => slack.id,
        "status" => "listening",
        "identity" => "@mimir in Deeptree"
      })

    assert_reply(ref, :ok)

    assert %{status: "listening", identity: "@mimir in Deeptree"} =
             Connections.get_connection(slack.account_id, slack.id)

    ref =
      push(socket, "connection_inbound", %{
        "connection_id" => slack.id,
        "message" => %{"chat" => "D1", "dm" => true, "text" => "hi"}
      })

    assert_reply(ref, :ok, %{status: "unrouted"})
  end

  test "a change to a held connection restarts it", %{socket: socket, slack: slack} do
    _socket = join_gateway(socket)
    assert_push("connection_start", _)

    {:ok, _} = Connections.update_connection(slack, %{}, %{"bot_token" => "xoxb-2"})
    assert_push("connection_stop", %{connection_id: _})
    assert_push("connection_start", %{secrets: %{"bot_token" => "xoxb-2"}})
  end

  test "a gateway that doesn't hold a connection can't speak for it", %{
    socket: socket,
    account: account
  } do
    {:ok, other} =
      Connections.create_connection(%{
        "account_id" => account.id,
        "name" => "tg",
        "connector" => "telegram"
      })

    socket = join_gateway(socket)

    ref =
      push(socket, "connection_inbound", %{
        "connection_id" => other.id,
        "message" => %{"chat" => "1", "text" => "x"}
      })

    assert_reply(ref, :error, %{reason: "not_held"})
  end

  test "a gateway over one Agent can't hold a connection open to any; keeping it to that Agent hands it over",
       %{account: account, slack: slack} do
    {:ok, mimir} = Norns.Agents.create_agent(account.id, %{name: "mimir", slug: "mimir"})

    {:ok, key} =
      Norns.Accounts.create_api_key(account.id, %{
        name: "mimir",
        scope: %{"kind" => "api", "agents" => [mimir.id]}
      })

    {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})

    {:ok, _, _socket} =
      subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
        "worker_id" => "mimir",
        "tools" => [],
        "connectors" => ["slack"]
      })

    refute_push("connection_start", _)
    assert Gateways.owner_worker(slack.id) == nil

    reason = Gateways.unheld_reason(slack, %{mimir.id => "mimir"})
    assert reason =~ "mimir (mimir) serves slack"
    assert reason =~ "open to any Agent"

    {:ok, slack} = Connections.update_connection(slack, %{"agent_id" => mimir.id})
    assert_push("connection_start", %{secrets: %{"bot_token" => "xoxb-1"}})
    assert Gateways.owner_worker(slack.id) == "mimir"
    assert Gateways.unheld_reason(slack) == nil
  end

  test "no gateway serving the connector is the reason given", %{slack: slack} do
    assert Gateways.unheld_reason(slack) == "No connected worker serves the slack connector."
  end

  test "records the service's id for a sent message, and feedback on it as an outcome", %{socket: socket, account: account, slack: slack} do
    socket = join_gateway(socket)
    assert_push("connection_start", _)

    subagent = create_subagent(account)
    {:ok, run} = Norns.Runs.create_run(%{account_id: account.id, subagent_id: subagent.id, trigger_type: "channel", status: "completed"})

    {:ok, out} =
      Connections.record_message(%{account_id: account.id, connection_id: slack.id, direction: "out", status: "pending", text: "hi", run_id: run.id})

    ref = push(socket, "connection_sent", %{"connection_id" => slack.id, "message_id" => out.id, "ok" => true, "external_id" => "171.0002"})
    assert_reply(ref, :ok)

    ref =
      push(socket, "connection_feedback", %{
        "connection_id" => slack.id,
        "feedback" => %{"message" => "171.0002", "kind" => "reaction", "reaction" => "thumbsup", "sender" => %{"id" => "U1"}}
      })

    assert_reply(ref, :ok, %{label: "positive", run_id: run_id})
    assert run_id == run.id

    ref = push(socket, "connection_feedback", %{"connection_id" => slack.id, "feedback" => %{"message" => "other", "kind" => "reaction", "reaction" => "+1"}})
    assert_reply(ref, :error, %{reason: "not_found"})
  end
end
