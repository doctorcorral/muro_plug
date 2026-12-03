defmodule MuroPlug.H2TransportTest do
  use ExUnit.Case, async: true

  import MuroPlug.TestClient

  alias MuroPlug.{H2App, H2Raw, MintClient, TestCert}

  @moduletag :capture_log

  setup_all do
    big = Path.join(TestCert.dir(), "h2_transport_big.bin")
    File.write!(big, :crypto.strong_rand_bytes(1_200_000))
    {:ok, big: big}
  end

  defp tls_mint(port, opts \\ []) do
    MintClient.connect(
      port,
      [scheme: :https, transport_opts: [cacertfile: TestCert.cacertfile(), verify: :verify_peer]] ++
        opts
    )
  end

  defp negotiated(port, advertised) do
    {:tls, s} = connect_tls(port, alpn_advertised_protocols: advertised)
    result = :ssl.negotiated_protocol(s)
    :ssl.close(s)
    result
  end

  describe "TLS with ALPN" do
    setup %{big: big} do
      {:ok, port: serve({H2App, test: self(), big: big}, TestCert.server_options())}
    end

    test "h2 is negotiated when offered, whatever the order", %{port: port} do
      assert negotiated(port, ["h2", "http/1.1"]) == {:ok, "h2"}
      assert negotiated(port, ["http/1.1", "h2"]) == {:ok, "h2"}
      assert negotiated(port, ["h2"]) == {:ok, "h2"}
    end

    test "http/1.1 is negotiated for a client that offers only it", %{port: port} do
      assert negotiated(port, ["http/1.1"]) == {:ok, "http/1.1"}
      r = request_tls(port, "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert {r.status, r.body, r.version} == {200, "hello", "HTTP/1.1"}
    end

    test "a client with no ALPN is served HTTP/1.1", %{port: port} do
      {:tls, s} = connect_tls(port)
      assert :ssl.negotiated_protocol(s) == {:error, :protocol_not_negotiated}
      :ok = :ssl.send(s, "GET /info HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert {:ok, %{status: 200, body: body}, ""} = read({:tls, s})
      assert body =~ " https "
      assert body =~ " HTTP/1.1 "
    end

    test "an unknown ALPN protocol is a handshake failure or HTTP/1.1, not h2", %{port: port} do
      refute negotiated_or_error(port, ["spdy/3"]) == {:ok, {:ok, "h2"}}
    end

    test "Mint over TLS: HTTP/2, the https scheme, TLS data, a 1.2 MB POST and GET", %{
      port: port,
      big: big
    } do
      c = tls_mint(port)
      assert MintClient.protocol(c) == :http2

      {c, ref} = MintClient.request(c, "GET", "/info?x=1")
      {c, r} = MintClient.await(c, ref)
      assert r.body =~ ~r/^GET https 127\.0\.0\.1:#{port} HTTP\/2 \/info\?x=1 /

      {c, ref} = MintClient.request(c, "GET", "/ssl")
      {c, r} = MintClient.await(c, ref)
      assert r.body == "true"

      body = :crypto.strong_rand_bytes(1_200_000)
      {c, ref} = MintClient.request(c, "POST", "/hash", [], body)
      {c, r} = MintClient.await(c, ref)
      assert r.body == "1200000:#{H2App.hash(body)}"

      {c, ref} = MintClient.request(c, "GET", "/big")
      {_c, r} = MintClient.await(c, ref)
      assert r.body == File.read!(big)
    end

    test "Mint offering http1 and http2 gets HTTP/2; offering http1 only gets HTTP/1.1", %{
      port: port
    } do
      assert MintClient.protocol(tls_mint(port, protocols: [:http1, :http2])) == :http2

      {:ok, conn} =
        Mint.HTTP.connect(:https, "127.0.0.1", port,
          protocols: [:http1],
          transport_opts: [cacertfile: TestCert.cacertfile()]
        )

      assert Mint.HTTP.protocol(conn) == :http1
      Mint.HTTP.close(conn)
    end

    test "the raw client over TLS: the same frames", %{port: port} do
      c = H2Raw.connect(port, tls: [])
      c = H2Raw.headers(c, 1, H2Raw.get_fields("/hello"), end_stream: true)
      assert {:ok, %{status: 200, body: "hello"}, _} = H2Raw.response(c, 1)
    end

    test "a plain TCP client on the TLS port gets no HTTP/2", %{port: port} do
      s = connect(port)
      :ok = :gen_tcp.send(s, H2Raw.preface())
      refute recv_all(s) =~ "HTTP/1.1"
    end
  end

  describe "TLS with http2: false" do
    setup %{big: big} do
      port =
        serve({H2App, test: self(), big: big}, TestCert.server_options() ++ [http2: false])

      {:ok, port: port}
    end

    test "h2 is not offered: HTTP/1.1 is negotiated", %{port: port} do
      assert negotiated(port, ["h2", "http/1.1"]) == {:ok, "http/1.1"}
      assert negotiated(port, ["http/1.1"]) == {:ok, "http/1.1"}
    end

    test "h2 alone is a handshake failure", %{port: port} do
      assert {:error, _} = negotiated_or_error(port, ["h2"])
    end

    test "requests are HTTP/1.1", %{port: port} do
      r = request_tls(port, "GET /info HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert r.body =~ " HTTP/1.1 "
    end
  end

  describe "TLS with ALPN [\"http/1.1\"] and http2 on" do
    test "h2 is not negotiated though the client offers it", %{big: big} do
      port =
        serve(
          {H2App, test: self(), big: big},
          TestCert.server_options() ++ [alpn_preferred_protocols: ["http/1.1"]]
        )

      assert negotiated(port, ["h2", "http/1.1"]) == {:ok, "http/1.1"}
      r = request_tls(port, "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert r.body == "hello"
    end
  end

  describe "h2c on plain TCP" do
    setup %{big: big} do
      {:ok, port: serve({H2App, test: self(), big: big}, [])}
    end

    test "prior knowledge: the preface starts HTTP/2", %{port: port} do
      c = H2Raw.connect(port)
      c = H2Raw.headers(c, 1, H2Raw.get_fields("/info"), end_stream: true)
      {:ok, r, _} = H2Raw.response(c, 1)
      assert r.body =~ ~r/^GET http .* HTTP\/2 /
    end

    test "the preface may arrive in pieces", %{port: port} do
      s = connect(port)
      pre = H2Raw.preface()

      for piece <- [binary_part(pre, 0, 4), binary_part(pre, 4, 10), binary_part(pre, 14, 10)] do
        :ok = :gen_tcp.send(s, piece)
        Process.sleep(30)
      end

      :ok = :gen_tcp.send(s, H2Raw.frame(:settings, 0, 0, <<>>))
      c = %H2Raw{sock: {:tcp, s}, enc: HPAX.new(4096), dec: HPAX.new(4096)}
      {{:settings, 0, 0, _}, c} = H2Raw.next(c)
      c = H2Raw.headers(c, 1, H2Raw.get_fields("/hello"), end_stream: true)
      assert {:ok, %{body: "hello"}, _} = H2Raw.response(c, 1)
    end

    test "HTTP/1.1 is served on the same port", %{port: port} do
      r = request(port, "GET /info HTTP/1.1\r\nHost: localhost\r\n\r\n")
      assert {r.status, r.body =~ " HTTP/1.1 "} == {200, true}
    end

    test "an HTTP/1.1 request split across writes is still HTTP/1.1", %{port: port} do
      s = connect(port)
      :ok = :gen_tcp.send(s, "PR")
      Process.sleep(30)
      :ok = :gen_tcp.send(s, "I * HTTP/1.1\r\nHost: h\r\n\r\n")
      assert {:ok, %{status: status}, _} = read(s)
      assert status in [200, 400, 501]
    end

    test "Mint with prior knowledge", %{port: port} do
      c = MintClient.connect(port)
      {c, ref} = MintClient.request(c, "POST", "/echo", [], "mint over h2c")
      {_c, r} = MintClient.await(c, ref)
      assert r.body == "mint over h2c"
    end

    test "HTTP/1.1 keep-alive connections and h2c connections run side by side", %{port: port} do
      s = connect(port)
      c = H2Raw.connect(port)
      :ok = :gen_tcp.send(s, "GET /hello HTTP/1.1\r\nHost: h\r\n\r\n")
      {:ok, r1, ""} = read(s)
      c = H2Raw.headers(c, 1, H2Raw.get_fields("/hello"), end_stream: true)
      {:ok, r2, _} = H2Raw.response(c, 1)
      :ok = :gen_tcp.send(s, "GET /hello HTTP/1.1\r\nHost: h\r\n\r\n")
      {:ok, r3, ""} = read(s)
      assert [r1.body, r2.body, r3.body] == ["hello", "hello", "hello"]
    end
  end

  describe "http2: false on plain TCP" do
    test "the preface is not HTTP/2", %{big: big} do
      port = serve({H2App, test: self(), big: big}, http2: false)
      s = connect(port)
      :ok = :gen_tcp.send(s, H2Raw.preface())
      data = recv_all(s)
      refute data =~ <<0, 0, 0, 4>>
      assert data =~ ~r/^HTTP\/1\.1 (400|505|501) /

      # HTTP/1.1 is unaffected.
      r = request(port, "GET /hello HTTP/1.1\r\nHost: h\r\n\r\n")
      assert r.body == "hello"
    end
  end

  defp recv_all(s, acc \\ <<>>) do
    case :gen_tcp.recv(s, 0, 1_000) do
      {:ok, d} -> recv_all(s, acc <> d)
      _ -> acc
    end
  end

  # `{:ok, :ssl.negotiated_protocol/1's answer}` or the handshake error.
  defp negotiated_or_error(port, advertised) do
    opts =
      [:binary, active: false, alpn_advertised_protocols: advertised] ++
        TestCert.client_options()

    case :ssl.connect({127, 0, 0, 1}, port, opts, 5_000) do
      {:ok, s} ->
        r = :ssl.negotiated_protocol(s)
        :ssl.close(s)
        {:ok, r}

      {:error, e} ->
        {:error, e}
    end
  end
end
