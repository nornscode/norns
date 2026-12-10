defmodule NornsWeb.Plugs.Auth do
  @moduledoc """
  Bearer token auth for the REST API.

  Assigns `current_tenant` and `realms`, the realm scope the key carries
  (`Norns.Realms`): `:all` for a legacy tenant key or an api key over all
  realms, a list of realm ids for an api key over some. Controllers narrow
  every read and write to `realms`.

  A worker key (`Norns.Tenants.ApiKey`, kind `worker`) is recognised and
  refused: its one job is the worker socket, and every REST route answers
  403 so that a key read out of a gard's process environment is worth
  nothing here.
  """

  import Plug.Conn

  alias Norns.Tenants.ApiKey

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, tenant, key} <- Norns.Tenants.authenticate(token) do
      case key do
        %ApiKey{scope: %{"kind" => "worker"}} ->
          conn
          |> put_status(403)
          |> Phoenix.Controller.json(%{error: "forbidden", reason: "this key is scoped to a gard worker and cannot use the API"})
          |> halt()

        _ ->
          conn
          |> assign(:current_tenant, tenant)
          |> assign(:realms, Norns.Tenants.realms_for(key))
          |> assign(:api_key_name, key_name(key))
      end
    else
      _ ->
        conn
        |> put_status(401)
        |> Phoenix.Controller.json(%{error: "unauthorized"})
        |> halt()
    end
  end

  # Recorded on runs the key starts, so a run says which caller it came from.
  defp key_name(%ApiKey{name: name}), do: name
  defp key_name(_legacy), do: "legacy"
end
