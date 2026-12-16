defmodule NornsWeb.GatewayStub do
  @moduledoc """
  Upstream for the credential gateway in tests. The gateway's Req call runs
  this plug in the calling process, so a test sets the handler in its own
  process dictionary with `set/1`.
  """

  @behaviour Plug

  def set(fun) when is_function(fun, 1), do: Process.put(__MODULE__, fun)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case Process.get(__MODULE__) do
      fun when is_function(fun, 1) -> fun.(conn)
      nil -> Plug.Conn.send_resp(conn, 599, "no upstream stub set")
    end
  end
end
