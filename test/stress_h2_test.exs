defmodule MuroPlug.StressH2Test do
  # Concurrent HTTP/2 load, over h2c (prior knowledge) and h2 (TLS +
  # ALPN): many clients with many multiplexed streams, interleaved
  # chunked responses, large bodies, RST_STREAM cancellations, tight
  # flow-control windows, and HPACK table churn. Each test ends by
  # checking that every stream process is gone, the listener holds no
  # connection, and it still serves.
  use ExUnit.Case,
    async: true,
    parameterize: [%{scheme: :h2c}, %{scheme: :h2}]

  import Bitwise, only: [band: 2]

  alias MuroPlug.{H2Raw, MintClient, Stress}

  @moduletag :capture_log
  @moduletag :stress
  @moduletag timeout: 60_000

  setup %{scheme: scheme} do
    server = Stress.serve(scheme, [test: self()], http2: true)
    {:ok, server: server}
  end

  describe "multiplexing" do
    test "many clients each multiplex dozens of streams", %{server: server} do
      results =
        1..Stress.scale(10)
        |> Task.async_stream(
          fn client ->
            c = Stress.mint(server)
            c = Stress.run_specs(c, Stress.mixed_specs(client, 48))
            MintClient.close(c)
            :ok
          end,
          max_concurrency: Stress.scale(10),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server)
    end

    test "chunked responses interleave and keep each stream's order", %{server: server} do
      c = Stress.raw(server)
      sids = Enum.map(0..15, &(&1 * 2 + 1))

      c =
        Enum.reduce(sids, c, fn sid, c ->
          path =
            if rem(sid, 3) == 0,
              do: "/bytes/#{sid}/#{sid * 977}",
              else: "/stream/#{sid}/#{20 + sid}/#{1_000 + sid * 100}"

          H2Raw.headers(c, sid, H2Raw.get_fields(path), end_stream: true)
        end)

      {streams, c} = Stress.collect(c, sids)
      Stress.assert_h2_idle(Stress.only_connection(server))
      H2Raw.close(c)

      for sid <- sids do
        {_, _, _, expected} =
          if rem(sid, 3) == 0,
            do: Stress.spec({:bytes, sid, sid * 977}),
            else: Stress.spec({:stream, sid, 20 + sid, 1_000 + sid * 100})

        assert streams[sid].status == "200"
        assert Stress.body(streams[sid]) == expected, "stream #{sid}"
      end

      Stress.settle(server)
    end

    test "concurrent clients move multi-megabyte request and response bodies", %{server: server} do
      results =
        1..Stress.scale(4)
        |> Task.async_stream(
          fn client ->
            c = Stress.mint(server)

            c =
              Stress.run_specs(c, [
                {:echo, client, 1_500_000},
                {:hash, client + 10, 2_500_000},
                {:bytes, client + 20, 3_000_000},
                {:stream, client + 30, 64, 32_768}
              ])

            MintClient.close(c)
            :ok
          end,
          max_concurrency: Stress.scale(4),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server)
    end
  end

  describe "RST_STREAM" do
    test "cancelling parked, streaming and uploading streams frees their workers", %{
      server: server
    } do
      c = Stress.raw(server)
      handler = Stress.only_connection(server)
      baseline = Stress.linked(handler)

      holds = for n <- 0..9, do: 2 * n + 1
      endless = for n <- 10..19, do: 2 * n + 1
      uploads = for n <- 20..29, do: 2 * n + 1

      c =
        Enum.reduce(holds, c, &H2Raw.headers(&2, &1, H2Raw.get_fields("/hold"), end_stream: true))

      c =
        Enum.reduce(
          endless,
          c,
          &H2Raw.headers(&2, &1, H2Raw.get_fields("/endless"), end_stream: true)
        )

      c =
        Enum.reduce(uploads, c, fn sid, c ->
          c = H2Raw.headers(c, sid, H2Raw.get_fields("/upload_wait", [], method: "POST"))
          :ok = H2Raw.data(c, sid, Stress.pattern(sid, 3_000))
          c
        end)

      workers =
        Stress.await_reports(:hold, 10) ++
          Stress.await_reports(:endless, 10) ++ Stress.await_reports(:upload, 10)

      # The workers are linked to the connection while their streams run.
      assert Enum.all?(workers, &(&1 in Stress.linked(handler)))

      for sid <- holds ++ endless ++ uploads, do: :ok = H2Raw.rst_stream(c, sid, 8)

      Stress.eventually(fn -> Enum.all?(workers, &(not Process.alive?(&1))) end)
      Stress.eventually(fn -> Stress.linked(handler) == baseline end)
      Stress.assert_h2_idle(handler)

      # The connection is healthy: PING is answered and a new stream is served.
      :ok = H2Raw.ping(c, "stress!!")
      {{:ping, 1, 0, "stress!!"}, c} = H2Raw.await(c, &match?({:ping, 1, 0, _}, &1), 15_000)
      # The endless streams used up the connection window with data nobody read.
      :ok = H2Raw.window_update(c, 0, 1_000_000)
      c = H2Raw.headers(c, 61, H2Raw.get_fields("/hello"), end_stream: true)
      {streams, c} = Stress.collect(c, [61])
      H2Raw.close(c)
      assert {streams[61].status, Stress.body(streams[61])} == {"200", "hello"}

      Stress.settle(server)
    end

    test "a flood of streams reset as soon as they open", %{server: server} do
      c = Stress.raw(server)
      handler = Stress.only_connection(server)
      baseline = Stress.linked(handler)

      flood = 200

      c =
        Enum.reduce(1..flood, c, fn n, c ->
          sid = 2 * n - 1
          c = H2Raw.headers(c, sid, H2Raw.get_fields("/hold"), end_stream: true)
          :ok = H2Raw.rst_stream(c, sid, 8)
          c
        end)

      # Whichever workers got as far as the Plug are cancelled.
      Stress.eventually(fn -> Stress.linked(handler) == baseline end)
      Stress.assert_h2_idle(handler)
      last = 2 * flood + 1
      c = H2Raw.headers(c, last, H2Raw.get_fields("/bytes/9/5000"), end_stream: true)
      {streams, c} = Stress.collect(c, [last])
      H2Raw.close(c)
      assert Stress.body(streams[last]) == Stress.pattern(9, 5000)

      Stress.settle(server)
    end

    test "a rapid-reset flood ends the connection with ENHANCE_YOUR_CALM and frees every worker",
         %{server: server} do
      c = Stress.raw(server)

      # One header block that does not touch the HPACK table, so every
      # HEADERS can be written ahead of time: 1,100 streams, each reset.
      fields = H2Raw.get_fields("/hold")

      {block, _} =
        HPAX.encode(Enum.map(fields, fn {n, v} -> {:no_store, n, v} end), HPAX.new(4096))

      block = IO.iodata_to_binary(block)

      burst =
        for n <- 1..1_100, into: <<>> do
          sid = 2 * n - 1

          H2Raw.frame(:headers, 5, sid, block) <>
            H2Raw.frame(:rst_stream, 0, sid, <<8::32>>)
        end

      # The server may close before it has read it all.
      _ = H2Raw.tx(c, burst)
      {_, frames, _} = H2Raw.drain(c, [], 15_000)
      assert H2Raw.goaway_code(frames) == 11
      H2Raw.close(c)

      Stress.settle(server)
    end

    test "clients that reset half their streams do not disturb the others", %{server: server} do
      results =
        1..Stress.scale(6)
        |> Task.async_stream(
          fn client ->
            c = Stress.raw(server)
            sids = for n <- 0..39, do: 2 * n + 1
            {keep, drop} = Enum.split_with(sids, &(rem(div(&1, 2), 2) == 0))

            c =
              Enum.reduce(sids, c, fn sid, c ->
                path =
                  if sid in keep,
                    do: "/bytes/#{client}/#{sid * 311}",
                    else: "/stream/#{client}/500/4096"

                H2Raw.headers(c, sid, H2Raw.get_fields(path), end_stream: true)
              end)

            for sid <- drop, do: :ok = H2Raw.rst_stream(c, sid, 8)
            {streams, c} = Stress.collect(c, keep)

            for sid <- keep do
              assert Stress.body(streams[sid]) == Stress.pattern(client, sid * 311)
            end

            H2Raw.close(c)
            :ok
          end,
          max_concurrency: Stress.scale(6),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server)
    end
  end

  describe "flow control" do
    test "the server never sends past a tight stream window, and resumes on WINDOW_UPDATE", %{
      server: server
    } do
      total = 100_000
      window = 1_000
      c = Stress.raw(server, settings: [{4, window}])
      c = H2Raw.headers(c, 1, H2Raw.get_fields("/bytes/5/#{total}"), end_stream: true)

      {body, c} = drip(c, 1, window, 0, [])
      H2Raw.close(c)
      assert body == Stress.pattern(5, total)
      Stress.settle(server)
    end

    # Read DATA; whenever the granted window is used up, grant 700 more.
    defp drip(c, sid, granted, got, acc) do
      case H2Raw.next(c, 10_000) do
        {{:data, flags, ^sid, payload}, c} ->
          got = got + byte_size(payload)
          assert got <= granted, "DATA past the window: #{got} > #{granted}"
          acc = [acc, payload]

          cond do
            band(flags, 1) == 1 ->
              {IO.iodata_to_binary(acc), c}

            got == granted ->
              :ok = H2Raw.window_update(c, 0, 700)
              :ok = H2Raw.window_update(c, sid, 700)
              drip(c, sid, granted + 700, got, acc)

            true ->
              drip(c, sid, granted, got, acc)
          end

        {{:headers, _, ^sid, _}, c} ->
          drip(c, sid, granted, got, acc)

        {{_type, _, _, _}, c} ->
          drip(c, sid, granted, got, acc)
      end
    end

    test "many streams share a 512-octet window each", %{server: server} do
      c = Stress.raw(server, settings: [{4, 512}])
      sids = for n <- 0..7, do: 2 * n + 1

      c =
        Enum.reduce(sids, c, fn sid, c ->
          H2Raw.headers(c, sid, H2Raw.get_fields("/bytes/#{sid}/40000"), end_stream: true)
        end)

      {streams, c} = Stress.collect(c, sids)
      H2Raw.close(c)

      for sid <- sids do
        assert Stress.body(streams[sid]) == Stress.pattern(sid, 40_000), "stream #{sid}"
      end

      Stress.settle(server)
    end
  end

  describe "request body backpressure" do
    setup %{scheme: scheme} do
      small = Stress.serve(scheme, [test: self()], http2_options: [initial_window_size: 2_048])
      {:ok, small: small}
    end

    test "uploads through a 2 KiB receive window from concurrent clients", %{small: small} do
      results =
        1..Stress.scale(4)
        |> Task.async_stream(
          fn client ->
            c = Stress.mint(small)
            # The server's SETTINGS have been applied once a response is back.
            c = Stress.run_specs(c, [{:bytes, 0, 0}])
            c = Stress.run_specs(c, [{:hash, client, 150_000}, {:echo, client + 1, 60_000}])
            MintClient.close(c)
            :ok
          end,
          max_concurrency: Stress.scale(4),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(small)
    end
  end

  describe "HPACK" do
    defp churn_fields(i) do
      varied =
        for j <- 1..(1 + rem(i, 9)) do
          {"x-churn-#{i}-#{j}",
           Stress.hash(<<i::32, j::32>>) <> String.duplicate("v", 20 + rem(i * j, 150))}
        end

      [{"x-stable", "same-every-time"}, {"x-index", Integer.to_string(i)} | varied]
    end

    defp expected_headers(fields) do
      fields |> Enum.map(fn {k, v} -> k <> ": " <> v end) |> Enum.sort() |> Enum.join("\n")
    end

    test "one connection churns the dynamic table: eviction, resizes, CONTINUATION", %{
      server: server
    } do
      c = Stress.raw(server)

      c =
        Enum.reduce(0..7, c, fn batch, c ->
          # The encoder's table shrinks to 256, then back to 4096.
          c =
            case batch do
              2 -> %{c | enc: HPAX.resize(c.enc, 256)}
              5 -> %{c | enc: HPAX.resize(c.enc, 4_096)}
              _ -> c
            end

          items = for n <- 1..15, do: {batch * 15 + n, 2 * (batch * 15 + n) - 1}

          c =
            Enum.reduce(items, c, fn {i, sid}, c ->
              opts =
                if rem(i, 10) == 0, do: [end_stream: true, split: 48], else: [end_stream: true]

              H2Raw.headers(c, sid, H2Raw.get_fields("/headers", churn_fields(i)), opts)
            end)

          {streams, c} = Stress.collect(c, Enum.map(items, &elem(&1, 1)))

          for {i, sid} <- items do
            assert streams[sid].status == "200"
            assert Stress.body(streams[sid]) == expected_headers(churn_fields(i)), "request #{i}"
          end

          c
        end)

      Stress.assert_h2_idle(Stress.only_connection(server))
      H2Raw.close(c)
      Stress.settle(server)
    end

    test "concurrent clients send varied header sets", %{server: server} do
      results =
        1..Stress.scale(6)
        |> Task.async_stream(
          fn client ->
            c = Stress.mint(server)

            {c, refs} =
              Enum.reduce(1..30, {c, []}, fn n, {c, refs} ->
                fields = churn_fields(client * 100 + n)
                {c, ref} = MintClient.request(c, "GET", "/headers", fields)
                {c, [{ref, fields} | refs]}
              end)

            c =
              refs
              |> Enum.reverse()
              |> Enum.reduce(c, fn {ref, fields}, c ->
                {c, r} = MintClient.await(c, ref)
                assert {r.status, r.body} == {200, expected_headers(fields)}
                c
              end)

            MintClient.close(c)
            :ok
          end,
          max_concurrency: Stress.scale(6),
          timeout: 40_000
        )
        |> Enum.to_list()

      assert Enum.all?(results, &(&1 == {:ok, :ok}))
      Stress.settle(server)
    end
  end
end
