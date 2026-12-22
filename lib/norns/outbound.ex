defmodule Norns.Outbound do
  @moduledoc """
  Requests to a URL someone gave us (run webhooks, serverless worker wakes),
  kept off the network Norns itself runs in.

  A Req adapter: pass `adapter: Norns.Outbound`. It resolves the host,
  connects only to a public address, and connects to the very address it
  checked, so a name that resolves differently a moment later gains nothing.
  Turn redirects off with it (`redirect: false`).

  `config :norns, :private_url_hosts` (`NORNS_PRIVATE_URL_HOSTS`, comma
  separated) names hosts that may be private: an exact name or address,
  `.suffix` for everything under it, or `*` for any. For a self-hosted Norns
  whose receivers are on its own network.
  """

  import Bitwise

  defmodule BlockedError do
    defexception [:host]

    @impl true
    def message(%{host: host}), do: "#{host} is not a public address"
  end

  @private_suffixes ~w(.internal .local .localhost .flycast .lan)

  @doc """
  `:ok`, or `{:error, message}` for a URL that is not http(s) or plainly
  points at a private host. Resolves nothing: a name that turns out to be
  private is refused when it is called.
  """
  def check_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if allowed?(host) or not plainly_private?(host),
          do: :ok,
          else: {:error, "must be a public address"}

      _ ->
        {:error, "must be an http(s) URL"}
    end
  end

  def check_url(_), do: {:error, "must be an http(s) URL"}

  defp plainly_private?(host) do
    host = normalize(host)

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> not public?(ip)
      _ -> host == "localhost" or String.ends_with?(host, @private_suffixes)
    end
  end

  @doc "Whether an IP address is on the public internet."
  def public?({a, b, c, _}) do
    not (a in [0, 10, 127] or a >= 224 or
           (a == 100 and b in 64..127) or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 168) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 198 and b in [18, 19]) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113))
  end

  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: public?({hi >>> 8, hi &&& 255, lo >>> 8, lo &&& 255})
  # Teredo, documentation and 6to4 addresses, which can carry an IPv4 one.
  def public?({0x2001, 0, _, _, _, _, _, _}), do: false
  def public?({0x2001, 0xDB8, _, _, _, _, _, _}), do: false
  def public?({0x2002, _, _, _, _, _, _, _}), do: false
  def public?({a, _, _, _, _, _, _, _}), do: a in 0x2000..0x3FFF

  defp allowed?(host) do
    host = normalize(host)

    Application.get_env(:norns, :private_url_hosts, [])
    |> Enum.any?(fn
      "*" -> true
      "." <> _ = suffix -> String.ends_with?(host, suffix)
      name -> normalize(name) == host
    end)
  end

  defp normalize(host), do: host |> String.downcase() |> String.trim_trailing(".")

  # ------------------------------------------------------------- the request

  @doc "Send the request. The response has its status and headers; the body is dropped."
  def run(%Req.Request{} = request) do
    case deliver(request) do
      {:ok, status, headers} -> {request, Req.Response.new(status: status, headers: headers)}
      {:error, %{__exception__: true} = error} -> {request, error}
    end
  end

  defp deliver(%{url: %URI{} = uri} = request) do
    with {:ok, addresses} <- addresses(uri.host),
         {:ok, conn} <- connect(addresses, uri) do
      try do
        exchange(conn, uri, request)
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  defp addresses(host) do
    found = Enum.flat_map([:inet, :inet6], &lookup(host, &1))
    usable = if allowed?(host), do: found, else: Enum.filter(found, &public?/1)

    case {found, usable} do
      {[], _} -> transport_error(:nxdomain)
      {_, []} -> {:error, %BlockedError{host: host}}
      {_, usable} -> {:ok, Enum.uniq(usable)}
    end
  end

  defp lookup(host, family) do
    case :inet.getaddrs(String.to_charlist(host), family) do
      {:ok, ips} -> ips
      _ -> []
    end
  end

  defp connect(addresses, uri) do
    opts = [hostname: uri.host, mode: :passive, protocols: [:http1], transport_opts: [timeout: 15_000]]

    Enum.reduce_while(addresses, nil, fn ip, _ ->
      inet6 = if tuple_size(ip) == 8, do: [inet6: true], else: []
      opts = Keyword.update!(opts, :transport_opts, &(&1 ++ inet6))

      case Mint.HTTP.connect(String.to_existing_atom(uri.scheme), ip, uri.port, opts) do
        {:ok, conn} -> {:halt, {:ok, conn}}
        {:error, %{reason: reason}} -> {:cont, transport_error(reason)}
      end
    end)
  end

  defp exchange(conn, uri, request) do
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    headers = for {name, values} <- request.headers, value <- values, do: {name, value}
    method = request.method |> to_string() |> String.upcase()
    deadline = now() + (request.options[:receive_timeout] || 15_000)

    case Mint.HTTP.request(conn, method, path, headers, request.body) do
      {:ok, conn, _ref} -> await(conn, deadline, nil, [])
      {:error, _conn, %{reason: reason}} -> transport_error(reason)
    end
  end

  defp await(conn, deadline, status, headers) do
    case Mint.HTTP.recv(conn, 0, max(deadline - now(), 0)) do
      {:ok, conn, responses} ->
        status = Enum.find_value(responses, status, &with({:status, _, s} <- &1, do: s, else: (_ -> nil)))
        headers = headers ++ Enum.flat_map(responses, &with({:headers, _, h} <- &1, do: h, else: (_ -> [])))

        if Enum.any?(responses, &match?({:done, _}, &1)),
          do: {:ok, status, headers},
          else: await(conn, deadline, status, headers)

      {:error, _conn, %{reason: reason}, _responses} ->
        transport_error(reason)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp transport_error(reason) when is_atom(reason), do: {:error, %Req.TransportError{reason: reason}}
  defp transport_error(reason), do: {:error, %RuntimeError{message: "request failed: #{inspect(reason)}"}}
end
