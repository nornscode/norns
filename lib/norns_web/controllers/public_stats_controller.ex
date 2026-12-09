defmodule NornsWeb.PublicStatsController do
  @moduledoc """
  Unauthenticated, read-only counts for a public page (a company site, a
  status badge). 404 unless the operator enabled it, so an instance that
  never opted in looks no different from before.
  """
  use NornsWeb, :controller

  alias Norns.PublicStats

  def show(conn, _params) do
    if PublicStats.enabled?() do
      conn
      |> put_cors()
      |> put_resp_header("cache-control", "public, max-age=60")
      |> json(PublicStats.get())
    else
      conn |> put_status(:not_found) |> json(%{error: "not_found"})
    end
  end

  defp put_cors(conn) do
    origins = PublicStats.allowed_origins()
    origin = conn |> get_req_header("origin") |> List.first()

    cond do
      "*" in origins -> put_resp_header(conn, "access-control-allow-origin", "*")
      origin && origin in origins -> conn |> put_resp_header("access-control-allow-origin", origin) |> put_resp_header("vary", "origin")
      true -> conn
    end
  end
end
