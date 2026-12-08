defmodule NornsWeb.Plugs.RequireAllRealms do
  @moduledoc """
  Tenant-wide administration (keys, realms, gards, workers, serverless
  workers) needs a key over every realm. A key limited to some realms gets
  403: it could otherwise mint itself a wider key, or serve tools to agents
  of realms it cannot see.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    if conn.assigns[:realms] == :all do
      conn
    else
      conn
      |> put_status(403)
      |> Phoenix.Controller.json(%{error: "forbidden", reason: "this key is limited to some realms; this route needs a key over all realms"})
      |> halt()
    end
  end
end
