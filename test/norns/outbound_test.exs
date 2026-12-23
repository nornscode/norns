defmodule Norns.OutboundTest do
  use ExUnit.Case, async: false

  alias Norns.Outbound

  defp allow(hosts) do
    Application.put_env(:norns, :private_url_hosts, hosts)
    on_exit(fn -> Application.delete_env(:norns, :private_url_hosts) end)
  end

  # A one-request HTTP server on this machine; sends what it heard here.
  defp server(answer) do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, heard} = :gen_tcp.recv(socket, 0)
      send(test, {:heard, heard})
      :gen_tcp.send(socket, answer)
      Process.sleep(500)
    end)

    port
  end

  defp post(url, opts \\ []) do
    [url: url, body: "{}", adapter: Outbound, redirect: false, retry: false]
    |> Keyword.merge(opts)
    |> Req.post()
  end

  test "public addresses" do
    for ip <- ["1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111", "::ffff:1.1.1.1"] do
      {:ok, ip} = :inet.parse_address(to_charlist(ip))
      assert Outbound.public?(ip), inspect(ip)
    end

    for ip <- ~w(127.0.0.1 10.1.2.3 172.16.0.1 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0 224.0.0.1
                 255.255.255.255 ::1 :: fdaa::3 fe80::1 ::ffff:127.0.0.1 ::ffff:10.0.0.1 64:ff9b::a00:1
                 2002:a00:1:: 2001::1) do
      {:ok, ip} = :inet.parse_address(to_charlist(ip))
      refute Outbound.public?(ip), inspect(ip)
    end
  end

  test "check_url refuses private hosts and other schemes" do
    assert :ok = Outbound.check_url("https://hooks.example.com/x")

    for url <- ~w(http://localhost:4000 http://127.0.0.1/ http://[::1]/ http://[fdaa::3]:4000 http://db.internal
                  http://DB.Internal./ http://169.254.169.254/latest ftp://example.com /path http://) do
      assert {:error, _} = Outbound.check_url(url), url
    end

    allow(["db.internal", ".flycast"])
    assert :ok = Outbound.check_url("http://db.internal:80/")
    assert :ok = Outbound.check_url("http://app.flycast/")
    assert {:error, _} = Outbound.check_url("http://other.internal/")
  end

  test "a name that resolves to a private address is never connected to" do
    port = server("HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")

    # Spellings of 127.0.0.1 that the check on the URL alone doesn't know.
    for host <- ["localhost", "2130706433", "127.1"] do
      assert {:error, %Outbound.BlockedError{}} = post("http://#{host}:#{port}/")
    end

    refute_received {:heard, _}
  end

  test "sends the request and gives the status; redirects are not followed" do
    allow(["localhost"])
    port = server("HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:1/\r\ncontent-length: 2\r\n\r\nhi")
    assert {:ok, %{status: 302}} = post("http://localhost:#{port}/a?b=c", headers: [{"x-norns-event", "run.test"}])

    assert_received {:heard, "POST /a?b=c HTTP/1.1\r\n" <> rest}
    assert rest =~ "host: localhost:#{port}"
    assert rest =~ "x-norns-event: run.test"
    assert rest =~ ~r/content-length: 2\r\n/
    assert String.ends_with?(rest, "\r\n\r\n{}")
  end

  test "a slow answer and a refused connection are transport errors" do
    allow(["127.0.0.1"])
    port = server("")
    assert {:error, %Req.TransportError{reason: :timeout}} = post("http://127.0.0.1:#{port}/", receive_timeout: 100)
    assert {:error, %Req.TransportError{reason: :econnrefused}} = post("http://127.0.0.1:1/")
  end
end
