defmodule Norns.OAuthStub do
  @moduledoc """
  A fake OAuth provider for `Norns.OAuth` tests. The test config points its
  HTTP calls here (`:oauth_req_options`). `POST .../token` answers a code
  or a refresh token with a fresh access token; `GET .../userinfo` answers
  an email. Each request is sent to the test that called `install/1` as
  `{:oauth_request, path, params}`.
  """

  @behaviour Plug
  @listener {__MODULE__, :listener}

  def install(opts \\ []) do
    :persistent_term.put(@listener, {self(), Map.new(opts)})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(@listener) end)
    :ok
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    {pid, opts} = :persistent_term.get(@listener, {nil, %{}})
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    params = URI.decode_query(body)
    if pid, do: send(pid, {:oauth_request, conn.request_path, params})
    if pid, do: send(pid, {:oauth_method, conn.request_path, conn.method})

    {status, reply} =
      case {conn.request_path, params["grant_type"]} do
        {"/token", "authorization_code"} ->
          if params["code"] == "good" and params["code_verifier"] not in [nil, ""],
            do: {200, tokens(opts, Map.get(opts, :access, "access-1"), "refresh-1")},
            else: {400, %{"error" => "invalid_grant"}}

        {"/token", "refresh_token"} ->
          if Map.get(opts, :refresh_fails, false),
            do: {400, %{"error" => "invalid_grant"}},
            else: {200, tokens(opts, "access-#{System.unique_integer([:positive])}", nil)}

        {"/userinfo", _} ->
          {200, %{"email" => Map.get(opts, :email, "dana@example.com"), "sub" => "123"}}

        _ ->
          {404, %{"error" => "not_found"}}
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(reply))
  end

  defp tokens(opts, access, refresh) do
    %{
      "access_token" => access,
      "expires_in" => Map.get(opts, :expires_in, 3600),
      "scope" => "openid email",
      "token_type" => "Bearer"
    }
    |> then(fn t -> if refresh, do: Map.put(t, "refresh_token", refresh), else: t end)
  end
end
