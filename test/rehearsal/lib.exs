# Shared by worker.exs and harness.exs. Elixir and OTP standard library
# only (JSON, :gen_tcp, :httpc, :crypto): no Mix project, no Norns code,
# nothing to fetch. The rehearsal talks to Norns the way an outside client
# does, over HTTP and the worker WebSocket.

defmodule Rehearsal.Env do
  def get(name, default \\ nil) do
    case System.get_env(name) do
      nil when is_nil(default) -> raise "#{name} is not set"
      nil -> default
      value -> value
    end
  end

  def int(name, default), do: name |> get(to_string(default)) |> String.to_integer()
end

defmodule Rehearsal.Ledger do
  @moduledoc """
  Append-only JSON lines in a directory Norns never writes to. Each line is
  fsynced before the caller goes on, so an effect is on disk before the
  worker acknowledges it.
  """

  def now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  def append(file, entry) do
    dir = Rehearsal.Env.get("LEDGER", "/ledger")
    line = JSON.encode!(Map.put_new(entry, "ts", now())) <> "\n"
    {:ok, f} = :file.open(String.to_charlist(Path.join(dir, file)), [:append, :raw, :binary])
    :ok = :file.write(f, line)
    :ok = :file.sync(f)
    :ok = :file.close(f)
  end

  def read(path) do
    case File.read(path) do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  def log(who, message), do: IO.puts("#{now()} [#{who}] #{message}")
end

defmodule Rehearsal.WS do
  @moduledoc "A minimal RFC 6455 client: text frames, fragmentation, ping/pong, close."

  def connect(host, port, path) do
    with {:ok, sock} <- :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false, packet: :raw], 5_000) do
      key = Base.encode64(:crypto.strong_rand_bytes(16))

      :ok =
        :gen_tcp.send(
          sock,
          "GET #{path} HTTP/1.1\r\nHost: #{host}:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
            "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )

      case read_head(sock, "") do
        {:ok, "HTTP/1.1 101" <> _, rest} ->
          {:ok, %{sock: sock, buf: rest, frag: nil}}

        {:ok, head, _} ->
          :gen_tcp.close(sock)
          {:error, {:handshake, head |> String.split("\r\n") |> hd()}}

        error ->
          :gen_tcp.close(sock)
          error
      end
    end
  end

  defp read_head(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        with {:ok, data} <- :gen_tcp.recv(sock, 0, 5_000), do: read_head(sock, acc <> data)
    end
  end

  def send_text(%{sock: sock}, text), do: :gen_tcp.send(sock, frame(0x1, text))

  def close(%{sock: sock}), do: :gen_tcp.close(sock)

  @doc "Messages that arrived within `timeout` ms: `{:ok, [text], ws}`, or `{:closed, reason}`."
  def recv(ws, timeout) do
    case parse(ws, []) do
      {:closed, _} = closed ->
        closed

      {ws, [_ | _] = texts} ->
        {:ok, texts, ws}

      {ws, []} ->
        case :gen_tcp.recv(ws.sock, 0, timeout) do
          {:ok, data} -> recv(%{ws | buf: ws.buf <> data}, 0)
          {:error, :timeout} -> {:ok, [], ws}
          {:error, reason} -> {:closed, reason}
        end
    end
  end

  defp parse(%{buf: buf} = ws, texts) do
    case take_frame(buf) do
      :more ->
        {ws, Enum.reverse(texts)}

      {fin, opcode, payload, rest} ->
        ws = %{ws | buf: rest}

        case opcode do
          op when op in [0x1, 0x2] and fin == 1 ->
            parse(ws, [payload | texts])

          op when op in [0x1, 0x2] ->
            parse(%{ws | frag: payload}, texts)

          0x0 when fin == 1 ->
            parse(%{ws | frag: nil}, [ws.frag <> payload | texts])

          0x0 ->
            parse(%{ws | frag: ws.frag <> payload}, texts)

          0x8 ->
            {:closed, :server_close}

          0x9 ->
            :gen_tcp.send(ws.sock, frame(0xA, payload))
            parse(ws, texts)

          _ ->
            parse(ws, texts)
        end
    end
  end

  defp take_frame(<<fin::1, _::3, op::4, masked::1, len::7, rest::binary>>) do
    {len, rest} =
      case {len, rest} do
        {126, <<n::16, r::binary>>} -> {n, r}
        {127, <<n::64, r::binary>>} -> {n, r}
        {126, _} -> {:more, rest}
        {127, _} -> {:more, rest}
        _ -> {len, rest}
      end

    mask_len = masked * 4

    cond do
      len == :more ->
        :more

      byte_size(rest) < mask_len + len ->
        :more

      masked == 1 ->
        <<key::binary-4, payload::binary-size(len), tail::binary>> = rest
        {fin, op, apply_mask(payload, key), tail}

      true ->
        <<payload::binary-size(len), tail::binary>> = rest
        {fin, op, payload, tail}
    end
  end

  defp take_frame(_), do: :more

  defp frame(opcode, payload) do
    key = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)

    len_bits =
      cond do
        len < 126 -> <<1::1, len::7>>
        len < 65_536 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    <<1::1, 0::3, opcode::4>> <> len_bits <> key <> apply_mask(payload, key)
  end

  defp apply_mask(payload, key) do
    size = byte_size(payload)
    :crypto.exor(payload, binary_part(:binary.copy(key, div(size, 4) + 1), 0, size))
  end
end

defmodule Rehearsal.Channel do
  @moduledoc "Phoenix channels, serializer 2.0.0: `[join_ref, ref, topic, event, payload]`."

  def encode(join_ref, ref, topic, event, payload), do: JSON.encode!([join_ref, ref, topic, event, payload])

  def decode(text) do
    [join_ref, ref, topic, event, payload] = JSON.decode!(text)
    %{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: payload}
  end
end

defmodule Rehearsal.HTTP do
  def start, do: {:ok, _} = Application.ensure_all_started([:inets, :ssl])

  def request(method, url, token, body \\ nil) do
    headers = [{~c"authorization", String.to_charlist("Bearer " <> token)}]

    request =
      if body,
        do: {String.to_charlist(url), headers, ~c"application/json", JSON.encode!(body)},
        else: {String.to_charlist(url), headers}

    case :httpc.request(method, request, [timeout: 15_000, connect_timeout: 3_000], body_format: :binary) do
      {:ok, {{_, status, _}, _headers, ""}} ->
        {:ok, status, nil}

      {:ok, {{_, status, _}, _headers, resp}} ->
        case JSON.decode(resp) do
          {:ok, decoded} -> {:ok, status, decoded}
          {:error, _} -> {:ok, status, resp}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
