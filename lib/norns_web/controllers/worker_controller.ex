defmodule NornsWeb.WorkerController do
  use NornsWeb, :controller

  alias Norns.Workers.WorkerRegistry

  @doc """
  Workers currently holding a connection for this account.

  The liveness half of the deployment picture: an operator (or provisioner)
  can see that a container is running, but only this endpoint says whether
  the worker inside it reached Norns and registered. A deployment that is
  "running" in Docker and absent here is crash-looping or can't connect.
  """
  def index(conn, _params) do
    account = conn.assigns.current_account
    json(conn, %{data: WorkerRegistry.connected_workers(account.id)})
  end
end
