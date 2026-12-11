defmodule NornsWeb.Plugs.RequireAllAgents do
  @moduledoc """
  Account-wide administration (keys, agents, gards, workers, serverless
  workers) needs a key over every agent. A key limited to some agents gets
  403: it could otherwise mint itself a wider key, or serve tools to subagents
  of agents it cannot see.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    if conn.assigns[:agents] == :all do
      conn
    else
      conn
      |> put_status(403)
      |> Phoenix.Controller.json(%{error: "forbidden", reason: "this key is limited to some agents; this route needs a key over all agents"})
      |> halt()
    end
  end
end
