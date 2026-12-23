defmodule NornsWeb.RequestLog do
  @moduledoc """
  The log level of a request's "POST /path" lines, for `Plug.Telemetry`. A
  webhook delivery isn't logged: the token in its path is the credential.
  """

  def level(%Plug.Conn{method: "POST", path_info: ["api", "v2", "hooks", _token | _]}), do: false
  def level(_conn), do: :info
end
