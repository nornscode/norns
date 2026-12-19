defmodule NornsWeb.GatewayController do
  @moduledoc """
  The credential gateway (`Norns.Credentials`, `docs/credentials.md`).

  A tool sends `ANY /gateway/<host>/<path>` with a stand-in (`nst_...`)
  where the secret would go: a header value (Basic auth too) or a query
  parameter. The gateway checks each stand-in, swaps in the real secret,
  forwards the request to `https://<host>/<path>`, and returns the response
  as it came. A request with no stand-in is refused: this is not an open
  proxy.

  Refusals answer JSON `{"error": {"code", "message"}}` with an
  `x-norns-gateway-error` header, so a tool can tell them from the upstream
  API's own errors. Redirects are not followed, so a secret can't be led to
  another host.
  """

  use NornsWeb, :controller

  require Logger

  alias Norns.Credentials

  # Hop-by-hop and Norns-side headers that never go upstream.
  @drop_request ~w(host content-length connection keep-alive transfer-encoding te upgrade
                   proxy-authorization proxy-connection accept-encoding cookie
                   x-forwarded-for x-forwarded-host x-forwarded-proto x-request-id)
  @drop_response ~w(connection keep-alive transfer-encoding content-length set-cookie)

  @methods %{"GET" => :get, "POST" => :post, "PUT" => :put, "PATCH" => :patch,
              "DELETE" => :delete, "HEAD" => :head, "OPTIONS" => :options}

  def forward(conn, _params) when not is_map_key(@methods, conn.method),
    do: refuse(conn, 405, "method_not_allowed", "the gateway does not forward #{conn.method}", %{})

  def forward(conn, %{"host" => host}) do
    host = String.downcase(host)
    path = conn.path_info |> Enum.drop(2) |> Enum.join("/")
    started = System.monotonic_time(:millisecond)

    # Which of the person's accounts an OAuth credential uses (an email);
    # none means their default. A Norns header, never sent upstream.
    account = conn |> get_req_header("x-norns-account") |> List.first()

    with {:ok, stand_ins} <- stand_ins(conn),
         {:ok, resolved} <- resolve_all(stand_ins, host, conn.method, path, conn.query_string, account),
         {:ok, body, conn} <- raw_body(conn),
         {:ok, response} <- send_upstream(conn, host, path, body, resolved) do
      duration = System.monotonic_time(:millisecond) - started

      Enum.each(resolved, fn {_stand_in, {_secret, credential, claims}} ->
        Credentials.record_use(claims, credential, %{
          "method" => conn.method,
          "host" => host,
          "path" => "/" <> path,
          "status" => response.status,
          "duration_ms" => duration
        })
      end)

      respond(conn, response)
    else
      {:error, status, code, message, detail} -> refuse(conn, status, code, message, detail)
    end
  end

  @doc """
  `GET /gateway/_accounts` with an OAuth credential's stand-in (as a Bearer
  token): the accounts the person has signed in there, and a link to add
  another. Nothing goes upstream.
  """
  def accounts(conn, _params) do
    with {:ok, [stand_in | _]} <- stand_ins(conn),
         {:ok, data} <- Credentials.accounts(stand_in) do
      json(conn, data)
    else
      {:error, status, code, message, detail} ->
        refuse(conn, status, code, message, detail)

      {:error, reason} ->
        {status, message} =
          case reason do
            :not_oauth -> {400, "this credential is not a personal sign-in"}
            other -> denial(other, "")
          end

        refuse(conn, status, to_string(reason), message, %{})
    end
  end

  # ------------------------------------------------------------ stand-ins

  defp stand_ins(conn) do
    found =
      (Enum.map(conn.req_headers, &elem(&1, 1)) ++ basic_auth(conn) ++ [conn.query_string])
      |> Enum.flat_map(&Credentials.find_stand_ins/1)
      |> Enum.uniq()

    case found do
      [] -> {:error, 401, "no_stand_in", "no credential stand-in (nst_...) on the request", %{}}
      list -> {:ok, list}
    end
  end

  defp basic_auth(conn) do
    for "basic " <> encoded <- conn |> get_req_header("authorization") |> Enum.map(&lower_scheme/1),
        {:ok, decoded} <- [Base.decode64(String.trim(encoded))],
        do: decoded
  end

  defp lower_scheme(value) do
    case String.split(value, " ", parts: 2) do
      [scheme, rest] -> String.downcase(scheme) <> " " <> rest
      _ -> value
    end
  end

  defp resolve_all(stand_ins, host, method, path, query, account) do
    Enum.reduce_while(stand_ins, {:ok, %{}}, fn stand_in, {:ok, acc} ->
      case Credentials.resolve(stand_in, host, account: account, path: path, query: query) do
        {:ok, secret, credential, claims} ->
          {:cont, {:ok, Map.put(acc, stand_in, {secret, credential, claims})}}

        {:error, reason, detail} ->
          audit_denied(stand_in, reason, host, method, path)
          {status, message} = denial(reason, host)
          {:halt, {:error, status, to_string(reason), message, detail}}
      end
    end)
  end

  defp audit_denied(stand_in, reason, host, method, path) do
    with {:ok, claims} <- Credentials.verify_stand_in(stand_in),
         credential when not is_nil(credential) <- Norns.Repo.get(Norns.Credentials.Credential, claims["c"]) do
      Credentials.record_denied(claims, %{
        "credential" => credential.name,
        "method" => method,
        "host" => host,
        "path" => "/" <> path,
        "denied" => to_string(reason)
      })
    end
  end

  defp denial(:expired, _), do: {401, "the stand-in has expired (they last one tool call)"}
  defp denial(:invalid, _), do: {401, "not a stand-in this Norns issued"}
  defp denial(:unknown_credential, _), do: {401, "the credential was deleted"}
  defp denial(:host_not_allowed, host), do: {403, "this credential may not be sent to #{host}"}
  defp denial(:no_person, _), do: {403, "this credential is a person's own, and the run acts for no person"}
  defp denial(:no_such_account, _), do: {404, "the person has not connected that account (see /gateway/_accounts)"}
  defp denial(:not_connected, _), do: {401, "the person has not connected this account yet"}
  defp denial(:sign_in_expired, _), do: {401, "the person's sign-in has expired; they need to sign in again at connect_url"}
  defp denial(:oauth_unavailable, _), do: {501, "OAuth credentials are not available on this Norns"}
  defp denial(:no_repo_scope, _), do: {403, "this GitHub App credential has no repositories in the tool's settings"}
  defp denial(:repo_not_in_scope, _), do: {403, "that repository is not among the tool's settings repos"}
  defp denial(:no_repo_in_request, _), do: {403, "a GitHub App credential only serves requests about one of its repositories"}
  defp denial(:not_installed, _), do: {403, "the GitHub App is not installed on that repository"}
  defp denial(:github_app_failed, _), do: {502, "GitHub did not issue a token for the App"}
  defp denial(reason, _), do: {502, "the credential could not be used (#{reason})"}

  # --------------------------------------------------------------- forward

  defp raw_body(conn) do
    case conn.assigns[:raw_body] do
      chunks when is_list(chunks) -> {:ok, IO.iodata_to_binary(chunks), conn}
      nil -> read_all(conn, [])
    end
  end

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn) do
      {:ok, chunk, conn} -> {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc])), conn}
      {:more, chunk, conn} -> read_all(conn, [chunk | acc])
      {:error, reason} -> {:error, 400, "bad_body", "could not read the request body: #{inspect(reason)}", %{}}
    end
  end

  defp send_upstream(conn, host, path, body, resolved) do
    headers =
      for {name, value} <- conn.req_headers,
          name not in @drop_request,
          not String.starts_with?(name, "x-norns-"),
          do: {name, substitute_header(name, value, resolved)}

    query = substitute(conn.query_string, resolved)
    url = "https://#{host}/#{path}" <> if(query == "", do: "", else: "?" <> query)

    options =
      [
        method: Map.fetch!(@methods, conn.method),
        url: url,
        headers: headers,
        # No body option for an empty body: Req sends a request that has one
        # as a POST, so a GET with body "" reached Google as messages.insert.
        body: if(body == "", do: nil, else: body),
        redirect: false,
        retry: false,
        decode_body: false,
        compressed: false,
        # A model call on an Agent's own key (`Norns.Agents.ModelKeys`) can
        # take minutes to answer; the LLM task itself times out at five.
        receive_timeout: 300_000
      ]
      |> Keyword.merge(Application.get_env(:norns, :gateway_req_options, []))

    case Req.request(options) do
      {:ok, response} ->
        {:ok, response}

      {:error, exception} ->
        Logger.info("gateway: #{host} unreachable: #{Exception.message(exception)}")
        {:error, 502, "upstream_unreachable", "could not reach #{host}", %{}}
    end
  end

  defp substitute_header("authorization", value, resolved) do
    case lower_scheme(value) do
      "basic " <> encoded ->
        case Base.decode64(String.trim(encoded)) do
          {:ok, decoded} -> "Basic " <> Base.encode64(substitute(decoded, resolved))
          :error -> value
        end

      _ ->
        substitute(value, resolved)
    end
  end

  defp substitute_header(_name, value, resolved), do: substitute(value, resolved)

  defp substitute(text, resolved) do
    Enum.reduce(resolved, text, fn {stand_in, {secret, _credential, _claims}}, text ->
      String.replace(text, stand_in, secret)
    end)
  end

  defp respond(conn, response) do
    conn =
      Enum.reduce(response.headers, conn, fn {name, values}, conn ->
        if name in @drop_response,
          do: conn,
          else: put_resp_header(conn, name, Enum.join(List.wrap(values), ", "))
      end)

    send_resp(conn, response.status, response.body || "")
  end

  defp refuse(conn, status, code, message, detail) do
    conn
    |> put_resp_header("x-norns-gateway-error", code)
    |> put_status(status)
    |> json(%{error: Map.merge(%{code: code, message: message}, detail)})
  end
end
