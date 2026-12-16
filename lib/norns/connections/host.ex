defmodule Norns.Connections.Host do
  @moduledoc """
  The app Norns runs in can hold connections itself, so no worker gateway
  is needed: Norns Cloud does this for Slack. The app names a module in
  `config :norns, :connection_host` that implements this behaviour.

  A connection marked `hosted` is never claimed by a worker gateway
  (`Norns.Connections.claimable/3`). The host claims it with
  `Norns.Connections.Gateways.claim/2`, then does what a gateway does:
  routes inbound messages with `Norns.Connections.Router.inbound/2`,
  receives `{:connection_deliver, payload}` for each reply, reports it with
  `Norns.Connections.Outbound.delivered/4`, and records the listener's
  state with `Norns.Connections.set_status/2`. It hears every account's
  connection changes on `Norns.Connections.changes_topic/0`.
  """

  alias Norns.Connections.Connection

  @doc "The host's name, for the Connections page (\"Norns Cloud\")."
  @callback title() :: String.t()

  @doc "Connectors the host can hold."
  @callback connectors() :: [String.t()]

  @doc "The secrets a hosted connection of `connector` needs."
  @callback secrets(connector :: String.t()) :: [String.t()]

  @doc """
  Setup steps for a hosted connection, shown on its page: maps with
  `"text"`, and optionally `"href"` (a link) or `"value"` (to copy).
  """
  @callback setup(Connection.t()) :: [map()]

  def module, do: Application.get_env(:norns, :connection_host)

  def title do
    case module() do
      nil -> nil
      mod -> mod.title()
    end
  end

  @doc "Whether this deployment can host connections of `connector`."
  def hosts?(connector) do
    case module() do
      nil -> false
      mod -> connector in mod.connectors()
    end
  end

  def secrets(connector), do: if(hosts?(connector), do: module().secrets(connector), else: [])

  def setup(%Connection{hosted: true, connector: connector} = connection) do
    if hosts?(connector), do: module().setup(connection), else: []
  end

  def setup(_connection), do: []
end
