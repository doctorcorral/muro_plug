defmodule MuroPlug.H2ConformanceTest do
  @moduledoc """
  Regressions for what h2spec 2.6.0 found (`scripts/h2spec.sh`): each test
  is one of its cases, run as a repeatable ExUnit test. The linger before
  a close (h2spec 3.8.1 and 7.1) is covered by `scripts/h2spec.sh` only: a
  TCP reset cannot be provoked reliably from an Erlang client.
  """
  use ExUnit.Case, async: true

  import MuroPlug.TestClient, only: [serve: 2, connect: 1, read: 1]

  alias MuroPlug.{H2App, TestCert}
  alias MuroPlug.H2Raw, as: R

  @moduletag :capture_log

  @stream_closed 5
  @protocol_error 1

  setup do
    {:ok,
     port: serve({H2App, test: self()}, []),
     tls: serve({H2App, test: self()}, TestCert.server_options())}
  end

  # HEADERS (no END_STREAM, so the Plug waits for a body), RST_STREAM and
  # then `frame`, in one write: the connection handles all three before
  # its stream table is cleaned up.
  defp batch(c, frame) do
    {block, enc} =
      HPAX.encode(Enum.map(R.get_fields("/echo"), fn {n, v} -> {:store, n, v} end), c.enc)

    :ok =
      R.tx(c, [
        R.frame(:headers, 4, 1, block),
        R.frame(:rst_stream, 0, 1, <<8::32>>),
        frame.(enc)
      ])

    %{c | enc: enc}
  end

  defp data_frame(_enc), do: R.frame(:data, 1, 1, "test")

  defp headers_frame(enc) do
    {block, _} =
      HPAX.encode(Enum.map(R.get_fields("/echo"), fn {n, v} -> {:store, n, v} end), enc)

    R.frame(:headers, 5, 1, block)
  end

  describe "a frame on a stream the peer reset (RFC 9113 5.1, closed)" do
    test "DATA in the same write as the RST_STREAM is a STREAM_CLOSED stream error", %{port: port} do
      c = port |> R.connect() |> batch(&data_frame/1)
      assert {:rst, @stream_closed, _} = R.response(c, 1)
    end

    test "HEADERS in the same write as the RST_STREAM is a STREAM_CLOSED error", %{port: port} do
      c = port |> R.connect() |> batch(&headers_frame/1)
      # A stream error or a connection error: RFC 9113 5.1 allows both.
      assert {kind, @stream_closed, _} = R.response(c, 1)
      assert kind in [:rst, :goaway]
    end

    test "DATA after the stream left the table is a STREAM_CLOSED stream error", %{port: port} do
      c = R.connect(port)
      c = R.headers(c, 1, R.get_fields("/echo"))
      :ok = R.rst_stream(c, 1, 8)
      Process.sleep(50)
      :ok = R.data(c, 1, "test", true)
      assert {:rst, @stream_closed, _} = R.response(c, 1)
    end

    test "the same over TLS", %{tls: port} do
      c = port |> R.connect(tls: []) |> batch(&data_frame/1)
      assert {:rst, @stream_closed, _} = R.response(c, 1)
    end

    test "the connection is still usable afterwards", %{port: port} do
      c = port |> R.connect() |> batch(&data_frame/1)
      assert {:rst, @stream_closed, c} = R.response(c, 1)
      c = R.headers(c, 3, R.get_fields("/hello"), end_stream: true)
      assert {:ok, %{body: "hello"}, _} = R.response(c, 3)
    end

    test "a stream the server reset itself stays quiet on late frames", %{port: port} do
      # A bad field makes the server reset stream 1; the DATA the client
      # had already sent behind it is dropped without a second RST_STREAM.
      c = R.connect(port)
      c = R.headers(c, 1, R.get_fields("/echo", [{"X-Up", "1"}]))
      assert {:rst, @protocol_error, c} = R.response(c, 1)
      :ok = R.data(c, 1, "late", true)
      :ok = R.ping(c, "12345678")
      assert {{:ping, 1, 0, "12345678"}, _} = R.await(c, &match?({:ping, _, _, _}, &1))
    end
  end

  describe "an invalid connection preface on a plain port (RFC 9113 3.4)" do
    test "a first line that is not an HTTP/1 request line is a PROTOCOL_ERROR GOAWAY", %{
      port: port
    } do
      s = connect(port)
      :ok = :gen_tcp.send(s, "INVALID CONNECTION PREFACE\r\n\r\n")
      c = %R{sock: {:tcp, s}, enc: HPAX.new(4096), dec: HPAX.new(4096)}
      {_, frames, _} = R.drain(c)
      assert R.goaway_code(frames) == @protocol_error
    end

    test "a preface that goes wrong after PRI is a PROTOCOL_ERROR GOAWAY", %{port: port} do
      s = connect(port)
      :ok = :gen_tcp.send(s, "PRI * HTTP/2.0\r\n\r\nXX\r\n\r\n")
      c = %R{sock: {:tcp, s}, enc: HPAX.new(4096), dec: HPAX.new(4096)}
      {_, frames, _} = R.drain(c)
      assert R.goaway_code(frames) == @protocol_error
    end

    test "the first read decides: a line split before its end is HTTP/1.1", %{port: port} do
      s = connect(port)
      :ok = :gen_tcp.send(s, "INVALID CONNECTION")
      Process.sleep(30)
      :ok = :gen_tcp.send(s, " PREFACE\r\n\r\n")
      assert {:ok, %{status: 400}, _} = read(s)
    end

    test "a malformed HTTP/1.x request line is still the book's 400", %{port: port} do
      s = connect(port)
      :ok = :gen_tcp.send(s, "GET/HTTP/1.1\r\nHost: h\r\n\r\n")
      assert {:ok, %{status: 400}, _} = read(s)
    end

    test "an HTTP/1.0 request is still served", %{port: port} do
      s = connect(port)
      :ok = :gen_tcp.send(s, "GET /hello HTTP/1.0\r\n\r\n")
      assert {:ok, %{status: 200, body: "hello"}, _} = read(s)
    end

    test "with http2: false the same bytes are the book's 400" do
      port = serve({H2App, test: self()}, http2: false)
      s = connect(port)
      :ok = :gen_tcp.send(s, "INVALID CONNECTION PREFACE\r\n\r\n")
      assert {:ok, %{status: 400}, _} = read(s)
    end
  end
end
