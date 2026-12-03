defmodule MuroPlug.H2ConnectionTest do
  use ExUnit.Case, async: true

  alias MuroPlug.H2.{Connection, Headers}
  alias MuroPlug.H2Raw

  # The pure connection value: bytes in, bytes and events out.

  defp frames(bin) do
    for <<len::24, type, flags, _::1, sid::31, payload::binary-size(len) <- bin>>,
      do: {type, flags, sid, payload}
  end

  defp out(c) do
    {iodata, c} = Connection.take_out(c)
    {frames(IO.iodata_to_binary(iodata)), c}
  end

  defp request_block(path) do
    {block, _} =
      HPAX.encode(
        for({n, v} <- H2Raw.get_fields(path), do: {:store, n, v}),
        HPAX.new(4096)
      )

    IO.iodata_to_binary(block)
  end

  test "a new connection has its SETTINGS queued and nothing else" do
    {[{4, 0, 0, payload}], c} = out(Connection.new())
    assert for(<<id::16, v::32 <- payload>>, do: {id, v}) == [{1, 4096}, {2, 0}, {3, 100}]
    assert {[], _} = out(c)
    refute Connection.closing?(c)
    assert Connection.active(c) == 0
  end

  test "config/1 fills in the defaults" do
    assert %{max_concurrent_streams: 100, max_body: 8_000_000} = Connection.config(%{})
    assert Connection.config(max_concurrent_streams: 3).max_concurrent_streams == 3
  end

  test "the preface and a SETTINGS are acknowledged" do
    c = Connection.new()
    {_, c} = out(c)
    c = Connection.input(c, H2Raw.preface() <> H2Raw.frame(:settings, 0, 0, <<>>))
    {fs, c} = out(c)
    assert {4, 1, 0, <<>>} in fs
    # The connection window grows from 65 535 to :connection_window.
    assert {8, 0, 0, <<1_048_576 - 65_535::32>>} in fs
    assert c.recv_conn == 1_048_576
  end

  test "bytes may arrive one at a time" do
    c = Connection.new()
    {_, c} = out(c)

    bytes =
      H2Raw.preface() <>
        H2Raw.frame(:settings, 0, 0, <<>>) <> H2Raw.frame(:ping, 0, 0, "12345678")

    c = for <<b <- bytes>>, reduce: c, do: (c -> Connection.input(c, <<b>>))
    {fs, _} = out(c)
    assert {6, 1, 0, "12345678"} in fs
    assert {4, 1, 0, <<>>} in fs
  end

  test "a wrong preface is a connection error" do
    c = Connection.new()
    {_, c} = out(c)
    c = Connection.input(c, "GET / HTTP/1.1\r\nHost: x\r\n\r\nxxxxxxxxxxxxxxxxxxxxxx")
    assert Connection.closing?(c)
  end

  test "a request's headers are one :request event; a body is :body events" do
    c = Connection.new()
    {_, c} = out(c)
    block = request_block("/p?q=1")

    c =
      Connection.input(
        c,
        H2Raw.preface() <>
          H2Raw.frame(:settings, 0, 0, <<>>) <>
          H2Raw.frame(:headers, 4, 1, block) <>
          H2Raw.frame(:data, 1, 1, "abc")
      )

    {events, c} = Connection.take_events(c)

    assert [{:request, req}, {:body, 1, {:data, "abc"}}, {:body, 1, :eof}] = events
    assert %{sid: 1, method: "GET", scheme: "http", path: "/p?q=1", end_stream: false} = req
    assert Connection.active(c) == 1
  end

  test "respond/5 on a stream that is not open is answered {:error, :closed}" do
    c = Connection.new()
    c = Connection.respond(c, 99, {:headers, "x", true}, nil, :from)
    assert {[{:reply, :from, {:error, :closed}}], _} = Connection.take_events(c)
  end

  test "a response is queued as HEADERS and DATA, and the stream is released" do
    c = Connection.new()
    {_, c} = out(c)

    c =
      Connection.input(
        c,
        H2Raw.preface() <>
          H2Raw.frame(:settings, 0, 0, <<>>) <>
          H2Raw.frame(:headers, 5, 1, request_block("/"))
      )

    {_, c} = out(c)
    {_, c} = Connection.take_events(c)
    block = Headers.encode([{":status", "200"}, {"content-length", "2"}])
    c = Connection.respond(c, 1, {:headers, block, false}, {"ok", true}, :from)
    {fs, c} = out(c)
    assert [{1, 4, 1, ^block}, {0, 1, 1, "ok"}] = fs
    assert {[{:reply, :from, :ok}], c} = Connection.take_events(c)
    assert Connection.active(c) == 0
  end

  test "shutdown/1 queues GOAWAY NO_ERROR and closes" do
    c = Connection.new()
    {_, c} = out(c)
    c = Connection.shutdown(c)
    assert Connection.closing?(c)
    assert {[{7, 0, 0, <<0::32, 0::32>>}], _} = out(c)
  end

  test "a WINDOW_UPDATE increment past 2^31-1 does not raise ArgumentError" do
    # A host option this large is refused at startup; Connection.new/1
    # is still reachable and must not raise when encoding the increment.
    handshake = H2Raw.preface() <> H2Raw.frame(:settings, 0, 0, <<>>)
    c = Connection.new(connection_window: 5_000_000_000)
    {_, c} = out(c)
    c = Connection.input(c, handshake)
    {fs, _} = out(c)
    windows = for {8, _, _, <<0::1, incr::31>>} <- fs, do: incr
    assert Enum.all?(windows, &(&1 <= 0x7FFFFFFF))
  end

  describe "MuroPlug.H2.Headers" do
    test "encode/1 is decoded by an independent HPACK implementation" do
      fields = [
        {":status", "200"},
        {"content-type", "text/plain"},
        {"x-custom", String.duplicate("v", 300)},
        {"set-cookie", "a=1"},
        {"set-cookie", "b=2"},
        {"content-length", "0"}
      ]

      {:ok, decoded, _} = HPAX.decode(Headers.encode(fields), HPAX.new(4096))
      assert Enum.map(decoded, fn {n, v} -> {n, v} end) == fields
    end

    test "decode/5 follows another encoder's dynamic table across blocks, with Huffman" do
      {b1, enc} =
        HPAX.encode(
          for({n, v} <- H2Raw.get_fields("/a", [{"x-k", "a-long-value"}]), do: {:store, n, v}),
          HPAX.new(4096)
        )

      {b2, _} =
        HPAX.encode(
          for({n, v} <- H2Raw.get_fields("/b", [{"x-k", "a-long-value"}]), do: {:store, n, v}),
          enc
        )

      t = Headers.new_table(4096)
      assert {:ok, t, f1, _} = Headers.decode(t, IO.iodata_to_binary(b1), :mRequest, true, 128)
      assert {":path", "/a"} in f1
      assert {:ok, _t, f2, _} = Headers.decode(t, IO.iodata_to_binary(b2), :mRequest, true, 128)
      assert {":path", "/b"} in f2
      assert {"x-k", "a-long-value"} in f2
    end

    test "decode/5 refuses an index outside the tables" do
      assert {:error, 9} =
               Headers.decode(
                 Headers.new_table(4096),
                 <<0xFF, 0xFF, 0xFF, 0x7F>>,
                 :mRequest,
                 true,
                 128
               )
    end
  end
end
