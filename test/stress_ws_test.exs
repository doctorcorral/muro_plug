defmodule MuroPlug.StressWebSocketTest do
  # Many concurrent Phoenix Channel / LiveView-style WebSocket sessions
  # (stateful JSON events and diffs) over ws:// and wss://: bursts,
  # fragmented messages with PING/PONG between the fragments, frames of
  # 64 KiB and more, connect/close churn, and peers that drop mid-frame.
  use ExUnit.Case,
    async: true,
    parameterize: [%{scheme: :ws}, %{scheme: :wss}]

  import MuroPlug.StressWS

  alias MuroPlug.{Stress, TestClient, WSClient}

  @moduletag :capture_log
  @moduletag :stress
  @moduletag timeout: 60_000

  setup %{scheme: scheme} do
    {:ok, server: Stress.serve(scheme, test: self())}
  end

  describe "sessions" do
    test "many concurrent LiveView-style sessions", %{server: server} do
      results =
        1..Stress.scale(40)
        |> Task.async_stream(&session(server, &1, 4),
          max_concurrency: Stress.scale(40),
          timeout: 40_000
        )
        |> Enum.map(fn {:ok, total} -> total end)

      # Each session adds up what it sent: 4 rounds of the six-event cycle.
      assert Enum.all?(results, &(&1 > 0))
      Stress.settle(server, ws: Stress.scale(40))
    end

    test "state is per connection: sessions with the same topic do not mix", %{server: server} do
      [a, b] = for _ <- 1..2, do: open(server)
      {_, a} = join(a, "lv:same")
      {_, b} = join(b, "lv:same")
      {ref, a} = event(a, "lv:same", "inc", %{"by" => 5})
      {%{"diff" => %{"0" => "5"}}, a} = reply(a, ref, "lv:same")
      {ref, b} = event(b, "lv:same", "inc", %{"by" => 2})
      {%{"diff" => %{"0" => "2"}}, b} = reply(b, ref, "lv:same")
      close(a)
      close(b)
      Stress.settle(server, ws: 2)
    end
  end

  describe "frames" do
    test "fragmented messages with PING/PONG between the fragments", %{server: server} do
      results =
        1..Stress.scale(12)
        |> Task.async_stream(
          fn id ->
            topic = "lv:frag#{id}"
            conn = open(server)
            {_, conn} = join(conn, topic)

            # Multi-byte characters, split mid-character between fragments.
            blob = String.duplicate("é€😀 #{id} ", 1_500)
            ref = Integer.to_string(conn.ref + 1)
            text = JSON.encode!(["1", ref, topic, "event", upload_payload(blob)])
            parts = split(text, [1, 4_001, 4_002, 9_000])
            [first | rest] = parts
            last = List.last(rest)
            middle = Enum.slice(rest, 0, length(rest) - 1)

            :ok = WSClient.send_frame(conn.s, :text, first, fin: false)

            for {part, k} <- Enum.with_index(middle) do
              :ok = WSClient.send_frame(conn.s, :ping, "p#{k}")
              :ok = WSClient.send_frame(conn.s, :continuation, part, fin: false)
            end

            :ok = WSClient.send_frame(conn.s, :ping, "last")
            :ok = WSClient.send_frame(conn.s, :continuation, last)

            conn =
              Enum.reduce(Enum.map(0..(length(middle) - 1), &"p#{&1}") ++ ["last"], conn, fn p,
                                                                                             conn ->
                {{:pong, ^p}, conn} = frame(conn)
                conn
              end)

            {%{"size" => size, "hash" => hash}, conn} = reply(conn, ref, topic)
            assert {size, hash} == {byte_size(blob), Stress.hash(blob)}

            # A fragmented binary message.
            bin = Stress.pattern(id, 150_000)
            [b1 | brest] = split(bin, [1, 20_000, 65_536, 65_537, 100_000, 149_999])
            :ok = WSClient.send_frame(conn.s, :binary, b1, fin: false)

            Enum.each(Enum.slice(brest, 0, length(brest) - 1), fn part ->
              :ok = WSClient.send_frame(conn.s, :continuation, part, fin: false)
            end)

            :ok = WSClient.send_frame(conn.s, :continuation, List.last(brest))
            sha = :crypto.hash(:sha256, bin)
            assert {{:binary, <<150_000::32, ^sha::binary-size(32)>>}, conn} = frame(conn)
            close(conn)
            :ok
          end,
          max_concurrency: Stress.scale(12),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server, ws: Stress.scale(12))
    end

    test "text and binary frames of 64 KiB and up, both ways", %{server: server} do
      sizes = [125, 126, 65_535, 65_536, 65_537, 262_144, 1_048_576]

      results =
        1..Stress.scale(4)
        |> Task.async_stream(
          fn id ->
            topic = "lv:big#{id}"
            conn = open(server)
            {_, conn} = join(conn, topic)

            conn =
              Enum.reduce(sizes, conn, fn size, conn ->
                data = Stress.pattern(id + size, size)
                sha = :crypto.hash(:sha256, data)
                :ok = WSClient.send_frame(conn.s, :binary, data)
                assert {{:binary, <<^size::32, ^sha::binary-size(32)>>}, conn} = frame(conn)

                blob = Base.encode64(data)
                {ref, conn} = event(conn, topic, "upload", %{"blob" => blob})
                {%{"size" => bsize, "hash" => hash}, conn} = reply(conn, ref, topic)
                assert {bsize, hash} == {byte_size(blob), Stress.hash(blob)}
                conn
              end)

            # The server sends big frames: binary, then text.
            {ref, conn} =
              event(conn, topic, "download", %{"seed" => id, "size" => 300_000, "binary" => true})

            {{:binary, bin}, conn} = frame(conn)
            assert bin == Stress.pattern(id, 300_000)
            {%{"size" => 300_000}, conn} = reply(conn, ref, topic)

            {_ref, conn} = event(conn, topic, "download", %{"seed" => id, "size" => 100_000})
            {["1", _, ^topic, "blob", %{"blob" => b64}], conn} = json(conn)
            assert Base.decode64!(b64) == Stress.pattern(id, 100_000)
            close(conn)
            :ok
          end,
          max_concurrency: Stress.scale(4),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server, ws: Stress.scale(4))
    end
  end

  describe "churn" do
    test "rapid connect, exchange and close", %{server: server} do
      n = Stress.scale(160)

      results =
        1..n
        |> Task.async_stream(
          fn i ->
            conn = open(server)

            conn =
              if rem(i, 7) == 0 do
                conn
              else
                topic = "lv:churn#{i}"
                {_, conn} = join(conn, topic)
                {ref, conn} = event(conn, topic, "inc", %{"by" => i})
                {%{"diff" => %{"0" => count}}, conn} = reply(conn, ref, topic)
                assert count == Integer.to_string(i)
                conn
              end

            close(conn)
            :ok
          end,
          max_concurrency: Stress.scale(24),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server, ws: n)
    end

    test "a client close with a custom code is answered", %{
      server: server
    } do
      for i <- 1..Stress.scale(20) do
        conn = open(server)
        code = 4_000 + i
        :ok = WSClient.send_frame(conn.s, :close, <<code::16, "bye"::binary>>)
        assert {^code, _reason} = Stress.ws_close_frame(conn.s, conn.buf)
        TestClient.close(conn.s)
      end

      Stress.settle(server, ws: Stress.scale(20))
    end
  end

  describe "peers that vanish" do
    test "drops with no close, mid-frame, with a close never read, and a full send buffer", %{
      server: server
    } do
      n = Stress.scale(40)

      1..n
      |> Task.async_stream(
        fn i ->
          topic = "lv:drop#{i}"
          conn = open(server)
          {_, conn} = join(conn, topic)

          case rem(i, 4) do
            0 ->
              TestClient.close(conn.s)

            1 ->
              # Half of a masked 100 KB frame, then gone.
              frame = WSClient.frame(:binary, Stress.pattern(i, 100_000))
              :ok = TestClient.send_bytes(conn.s, binary_part(frame, 0, 50_000))
              TestClient.close(conn.s)

            2 ->
              :ok = WSClient.send_frame(conn.s, :close, <<1000::16>>)
              TestClient.close(conn.s)

            3 ->
              # Ask for more than the socket buffers hold and never read it.
              for _ <- 1..8 do
                {_ref, _} =
                  event(conn, topic, "download", %{
                    "seed" => i,
                    "size" => 2_000_000,
                    "binary" => true
                  })
              end

              TestClient.close(conn.s)
          end

          :ok
        end,
        max_concurrency: Stress.scale(10),
        timeout: 40_000
      )
      |> Enum.each(&assert(&1 == {:ok, :ok}))

      Stress.settle(server, ws: n)
    end

    test "owners that die without closing their sockets", %{server: server} do
      parent = self()

      clients =
        for i <- 1..Stress.scale(20) do
          spawn(fn ->
            topic = "lv:die#{i}"
            conn = open(server)
            {_, conn} = join(conn, topic)
            {_ref, conn} = event(conn, topic, "burst", %{"n" => 50})
            send(parent, {:ready, self()})
            Process.sleep(:infinity)
            conn
          end)
        end

      for pid <- clients, do: assert_receive({:ready, ^pid}, 10_000)
      for pid <- clients, do: Process.exit(pid, :kill)
      Stress.settle(server, ws: Stress.scale(20))
    end
  end

  defp upload_payload(blob),
    do: %{"type" => "click", "event" => "upload", "value" => %{"blob" => blob}}

  # Cut `bin` at the given offsets.
  defp split(bin, offsets) do
    {parts, last} =
      Enum.reduce(offsets, {[], 0}, fn at, {acc, from} ->
        {[binary_part(bin, from, at - from) | acc], at}
      end)

    Enum.reverse([binary_part(bin, last, byte_size(bin) - last) | parts])
  end
end
