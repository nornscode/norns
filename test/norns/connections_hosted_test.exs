defmodule Norns.ConnectionsHostedTest do
  @moduledoc "Connections the app Norns runs in holds itself (`Norns.Connections.Host`)."
  use NornsWeb.ChannelCase, async: false

  alias Norns.Connections
  alias Norns.Connections.{Gateways, Host}
  alias NornsWeb.{WorkerChannel, WorkerSocket}

  defmodule TestHost do
    @behaviour Norns.Connections.Host
    def title, do: "Test Cloud"
    def connectors, do: ["slack"]
    def secrets("slack"), do: ["bot_token", "signing_secret"]
    def setup(c), do: [%{"text" => "Request URL", "value" => "https://host.test/#{c.id}"}]
  end

  setup do
    account = create_account()
    on_exit(fn -> Application.delete_env(:norns, :connection_host) end)
    %{account: account}
  end

  defp create(account, attrs) do
    Connections.create_connection(
      Map.merge(%{"account_id" => account.id, "name" => "slack", "connector" => "slack"}, attrs),
      %{"bot_token" => "xoxb-1", "signing_secret" => "s"}
    )
  end

  test "a connection can be hosted only where a host serves its connector", %{account: account} do
    assert {:error, changeset} = create(account, %{"hosted" => true})
    assert Keyword.has_key?(changeset.errors, :hosted)

    Application.put_env(:norns, :connection_host, TestHost)
    assert Host.hosts?("slack")
    refute Host.hosts?("telegram")
    assert {:ok, %{hosted: true} = connection} = create(account, %{"hosted" => true})
    assert [%{"value" => "https://host.test/" <> _}] = Host.setup(connection)
    assert Enum.map(Connections.list_hosted(["slack"]), & &1.id) == [connection.id]
    assert Gateways.unheld_reason(connection) == "Test Cloud hasn't started it."
  end

  test "worker gateways leave a hosted connection alone; the host hears changes", %{
    account: account
  } do
    Application.put_env(:norns, :connection_host, TestHost)
    Phoenix.PubSub.subscribe(Norns.PubSub, Connections.changes_topic())
    {:ok, connection} = create(account, %{"hosted" => true})
    assert_receive {:connection_changed, id} when id == connection.id

    {:ok, key} = Norns.Accounts.create_admin_key(account.id, "k")
    {:ok, socket} = connect(WorkerSocket, %{"token" => key.token})

    {:ok, _, _} =
      subscribe_and_join(socket, WorkerChannel, "worker:lobby", %{
        "worker_id" => "gw",
        "tools" => [],
        "agents" => "all",
        "connectors" => ["slack"]
      })

    refute_push("connection_start", _)
    assert Gateways.owner_worker(connection.id) == nil

    # The host claims it and gets its replies like a gateway would.
    assert :ok = Gateways.claim(connection.id, "test-cloud")
    assert Gateways.owner_worker(connection.id) == "test-cloud"

    # Unhosting it hands it to the worker gateway.
    Gateways.release(connection.id)
    {:ok, _} = Connections.update_connection(connection, %{"hosted" => false})
    assert_push("connection_start", %{secrets: %{"bot_token" => "xoxb-1"}})
  end
end
