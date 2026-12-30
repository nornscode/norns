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

  An app's key that makes creator keys (`mints_creator_keys`) may name one
  it made in the `norns-creator-key` header. The request then reaches
  that key's Agents instead of the app's own. The
  app stays who is calling, so with `acts_for_people` it still names its
  users in `caller`. The response repeats the header, so a client can tell
  that it was honoured. A name that isn't one of its keys is a 403.
  """

  import Plug.Conn

  alias Norns.Accounts.ApiKey

  @creator_key_header "norns-creator-key"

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
          |> assign(:api_key_name, key_name(key))
          |> assign(:acts_for_people, ApiKey.acts_for_people?(key))
          |> put_reach(key, get_req_header(conn, @creator_key_header))
      end
    else
      _ ->
        conn
        |> put_status(401)
        |> Phoenix.Controller.json(%{error: "unauthorized"})
        |> halt()
    end
  end

  # What the request may touch: the key's own reach, or that of a creator
  # key it made.
  defp put_reach(conn, key, []), do: assign_reach(conn, key)

  defp put_reach(conn, key, [name]) do
    with true <- ApiKey.mints_creator_keys?(key),
         %ApiKey{} = minted <- Norns.Accounts.get_minted_key(key, name) do
      conn |> put_resp_header(@creator_key_header, name) |> assign_reach(minted)
    else
      _ -> refuse_creator_key(conn)
    end
  end

  defp put_reach(conn, _key, _several), do: refuse_creator_key(conn)

  defp assign_reach(conn, key) do
    conn
    |> assign(:agents, Norns.Accounts.agents_for(key))
    |> assign(:creator, Norns.Accounts.creator_for(key))
    |> assign(:api_key, key)
  end

  defp refuse_creator_key(conn) do
    conn
    |> put_status(403)
    |> Phoenix.Controller.json(%{error: "forbidden", reason: "norns-creator-key must name one creator key this key made"})
    |> halt()
  end

  # Recorded on runs the key starts, so a run says which caller it came from.
  defp key_name(%ApiKey{name: name}), do: name
  defp key_name(_legacy), do: "legacy"
end
