defmodule NornsWeb.Plugs.Auth do
  @moduledoc """
  Bearer token auth for the REST API.

  Assigns `current_account` and `agents`, the agent scope the key carries
  (`Norns.Agents`): `:all` for a legacy account key or an api key over all
  agents, a list of agent ids for an api key over some. Controllers narrow
  every read and write to `agents`.

  A worker key (`Norns.Accounts.ApiKey`, kind `worker`) is recognised and
  refused: its one job is the worker socket, and every REST route answers
  403 so that a key read out of a gard's process environment is worth
  nothing here.
  """

  import Plug.Conn

  alias Norns.Accounts.ApiKey

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, account, key} <- Norns.Accounts.authenticate(token) do
      case key do
        %ApiKey{scope: %{"kind" => "worker"}} ->
          conn
          |> put_status(403)
          |> Phoenix.Controller.json(%{error: "forbidden", reason: "this key is scoped to a gard worker and cannot use the API"})
          |> halt()

        _ ->
          conn
          |> assign(:current_account, account)
          |> assign(:agents, Norns.Accounts.agents_for(key))
          |> assign(:api_key_name, key_name(key))
          |> assign(:creator, Norns.Accounts.creator_for(key))
          |> assign(:acts_for_people, ApiKey.acts_for_people?(key))
          |> assign(:api_key, key)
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
