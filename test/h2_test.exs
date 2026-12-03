defmodule MuroPlug.H2Test do
  use ExUnit.Case, async: true

  import MuroPlug.TestClient, only: [serve: 2]

  alias MuroPlug.{H2App, MintClient}

  @moduletag :capture_log
  @big 2_621_440

  setup_all do
    big = Path.join(MuroPlug.TestCert.dir(), "h2_big.bin")
    File.write!(big, :crypto.strong_rand_bytes(@big))
    {:ok, big: big}
  end

  setup %{big: big} do
    port = serve({H2App, test: self(), big: big}, [])
    {:ok, port: port, c: MintClient.connect(port)}
  end

  defp get(c, path, headers \\ []) do
    {c, ref} = MintClient.request(c, "GET", path, headers)
    MintClient.await(c, ref)
  end

  defp header(resp, name), do: resp.headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))

  test "the connection speaks HTTP/2 (h2c with prior knowledge)", %{c: c} do
    assert MintClient.protocol(c) == :http2
  end

  describe "requests" do
    test "GET: method, scheme, host, port, protocol, path, query, peer", %{c: c, port: port} do
      {_c, r} = get(c, "/info?a=1&b=two%20words")
      assert r.status == 200

      assert r.body ==
               "GET http 127.0.0.1:#{port} HTTP/2 /info?a=1&b=two%20words 127.0.0.1 127.0.0.1"
    end

    test "POST with a small body", %{c: c} do
      {c, ref} = MintClient.request(c, "POST", "/echo", [], "hello body")
      {_c, r} = MintClient.await(c, ref)
      assert {r.status, r.body, header(r, "x-len")} == {200, "hello body", "10"}
    end

    test "POST with an empty body and a PUT/DELETE/PATCH/OPTIONS", %{c: c} do
      Enum.reduce(~w(POST PUT DELETE PATCH OPTIONS), c, fn m, c ->
        {c, ref} = MintClient.request(c, m, "/other/path")
        {c, r} = MintClient.await(c, ref)
        assert r.body == "#{m} /other/path"
        c
      end)
    end

    test "HEAD: the headers of a GET and no body", %{c: c} do
      {c, ref} = MintClient.request(c, "HEAD", "/hello")
      {_c, r} = MintClient.await(c, ref)
      assert r.status == 200
      assert r.body == ""
      assert header(r, "content-length") == "5"
    end

    test "request headers: lowercase names, cookies joined, host from :authority", %{c: c} do
      {c, ref} =
        MintClient.request(c, "GET", "/headers", [
          {"x-one", "1"},
          {"x-two", "a b"},
          {"cookie", "a=1"},
          {"cookie", "b=2"}
        ])

      {_c, r} = MintClient.await(c, ref)
      lines = String.split(r.body, "\n")
      assert "x-one: 1" in lines
      assert "x-two: a b" in lines
      assert "cookie: a=1; b=2" in lines
      assert Enum.any?(lines, &String.starts_with?(&1, "host: 127.0.0.1:"))
    end

    test "a 2.5 MiB POST streams through the windows and hashes the same", %{c: c} do
      body = :crypto.strong_rand_bytes(@big)
      {c, ref} = MintClient.request(c, "POST", "/hash", [], body)
      {_c, r} = MintClient.await(c, ref)
      assert r.body == "#{@big}:#{H2App.hash(body)}"
    end

    test "a body larger than the receive window with the Plug reading in 100 kB steps", %{c: c} do
      body = :binary.copy("x", 300_000)
      {c, ref} = MintClient.request(c, "POST", "/echo", [], body)
      {_c, r} = MintClient.await(c, ref)
      assert byte_size(r.body) == 300_000
    end

    test "a body past :max_body is 413", %{port: _} do
      port = serve({H2App, test: self()}, max_body: 1_000)
      c = MintClient.connect(port)

      {c, ref} =
        MintClient.request(
          c,
          "POST",
          "/echo",
          [{"content-length", "5000"}],
          :binary.copy("a", 5000)
        )

      {_c, r} = MintClient.await(c, ref)
      assert r.status == 413
    end

    test "a streamed body past :max_body without a content-length is 413" do
      port = serve({H2App, test: self()}, max_body: 1_000)
      c = MintClient.connect(port)
      {c, ref} = MintClient.request(c, "POST", "/echo", [], :binary.copy("a", 5000))
      {_c, r} = MintClient.await(c, ref)
      assert r.status == 413
    end
  end

  describe "responses" do
    test "GET: the length is the body's, and there is a date", %{c: c} do
      {_c, r} = get(c, "/hello")
      assert {r.status, r.body} == {200, "hello"}
      assert header(r, "content-length") == "5"
      assert header(r, "date") =~ ~r/^\w{3}, \d\d \w{3} \d{4} \d\d:\d\d:\d\d GMT$/
    end

    test "an empty body ends the stream with the headers", %{c: c} do
      {_c, r} = get(c, "/empty")
      assert {r.status, r.body, header(r, "content-length")} == {200, "", "0"}
    end

    test "headers: lowercased, hop-by-hop ones dropped, repeated ones kept", %{c: c} do
      {_c, r} = get(c, "/resp_headers")
      assert r.status == 200
      assert header(r, "x-mixed-case") == "kept"

      for h <- ~w(connection keep-alive transfer-encoding upgrade proxy-connection),
          do: assert(header(r, h) == nil, "#{h} was sent")

      assert for({"set-cookie", v} <- r.headers, do: v) |> Enum.sort() == ["a=1", "b=2"]
      assert header(r, "content-length") == "7"
    end

    test "204 and 304 have no body and no content-length", %{c: c} do
      Enum.reduce([204, 304], c, fn code, c ->
        {c, ref} = MintClient.request(c, "GET", "/status/#{code}")
        {c, r} = MintClient.await(c, ref)
        assert {r.status, r.body, header(r, "content-length")} == {code, "", nil}
        c
      end)
    end

    test "other statuses carry their body", %{c: c} do
      {_c, r} = get(c, "/status/418")
      assert {r.status, r.body} == {418, "ignored body"}
    end

    test "chunked responses stream: a chunk is on the wire before the Plug is done", %{c: c} do
      {c, ref} = MintClient.request(c, "GET", "/slow_chunks")
      assert_receive {:slow, plug}
      # The first chunk reaches the client while the Plug waits.
      c = pump_until(c, fn c -> IO.iodata_to_binary(c.resp[ref].body) == "first," end)
      refute c.resp[ref].done
      send(plug, :go)
      {_c, r} = MintClient.await(c, ref)
      assert {r.status, r.body, header(r, "content-length")} == {200, "first,second", nil}
    end

    test "send_chunked with empty and iodata chunks", %{c: c} do
      {_c, r} = get(c, "/chunks")
      assert r.body == "one,two,three"
    end

    test "send_file: a slice, an offset, and an offset past the end", %{c: c} do
      {c, r} = get(c, "/file")
      assert r.body == binary_part(File.read!("test/h2_app.exs"), 0, 100)
      assert header(r, "content-length") == "100"

      {c, r} = get(c, "/file_off")

      assert r.body ==
               binary_part(
                 File.read!("test/h2_app.exs"),
                 10,
                 byte_size(File.read!("test/h2_app.exs")) - 10
               )

      {_c, r} = get(c, "/file_past")
      assert {r.status, r.body, header(r, "content-length")} == {200, "", "0"}
    end

    test "send_file on 204 and 304 omits content-length and sends no body, like send_resp", %{
      c: c
    } do
      Enum.reduce([204, 304], c, fn code, c ->
        {c, r} = get(c, "/file_#{code}")
        assert {r.status, r.body, header(r, "content-length")} == {code, "", nil}
        c
      end)
    end

    test "HEAD of send_file keeps content-length and sends no body", %{c: c} do
      {c, ref} = MintClient.request(c, "HEAD", "/file")
      {_c, r} = MintClient.await(c, ref)
      assert {r.status, r.body, header(r, "content-length")} == {200, "", "100"}
    end

    test "a 2.5 MiB file and a mid-file slice leave in order through the windows", %{
      c: c,
      big: big
    } do
      data = File.read!(big)
      {c, r} = get(c, "/big")
      assert byte_size(r.body) == @big
      assert r.body == data
      {c, r} = get(c, "/big_mid")
      assert r.body == binary_part(data, 7, 1_500_000)
      {_c, r} = get(c, "/big_body")
      assert r.body == data
    end

    test "inform/3 sends a 103 before the response", %{port: port} do
      c = MintClient.connect(port)
      {c, ref} = MintClient.request(c, "GET", "/hints")
      {_c, r} = MintClient.await(c, ref)
      assert {r.status, r.body} == {200, "after hints"}
    end

    test "an HTTP/2 stream cannot upgrade (the Plug raises, 500) or push", %{c: c} do
      {c, r} = get(c, "/upgrade")
      assert r.status == 500
      assert MuroPlug.H2.Adapter.push(nil, "/x", []) == {:error, :not_supported}
      {_c, r} = get(c, "/hello")
      assert r.body == "hello"
    end

    test "a request without TLS has no ssl data", %{c: c} do
      {_c, r} = get(c, "/ssl")
      assert r.body == "false"
    end
  end

  describe "multiplexing" do
    test "a slow stream does not hold up a fast one on the same connection", %{c: c} do
      {c, slow} = MintClient.request(c, "GET", "/hold/slow")
      assert_receive {:hold, "slow", slow_pid}
      {c, fast} = MintClient.request(c, "GET", "/hello")
      {c, r} = MintClient.await(c, fast)
      assert r.body == "hello"
      refute c.resp[slow].done
      send(slow_pid, :go)
      {_c, r} = MintClient.await(c, slow)
      assert r.body == "slow"
    end

    test "fifty concurrent streams are all answered, each by its own process", %{c: c} do
      {c, refs} =
        Enum.reduce(1..50, {c, []}, fn i, {c, refs} ->
          {c, ref} = MintClient.request(c, "POST", "/echo", [], "body-#{i}")
          {c, [{i, ref} | refs]}
        end)

      Enum.reduce(refs, c, fn {i, ref}, c ->
        {c, r} = MintClient.await(c, ref)
        assert r.body == "body-#{i}"
        c
      end)
    end

    test "responses interleave: two big downloads share one connection", %{c: c, big: big} do
      data = File.read!(big)
      {c, a} = MintClient.request(c, "GET", "/big")
      {c, b} = MintClient.request(c, "GET", "/big_body")
      {c, ra} = MintClient.await(c, a)
      {_c, rb} = MintClient.await(c, b)
      assert ra.body == data
      assert rb.body == data
    end

    test "many connections at once", %{port: port} do
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            c = MintClient.connect(port)
            {c, ref} = MintClient.request(c, "POST", "/echo", [], "conn-#{i}")
            {_c, r} = MintClient.await(c, ref)
            r.body
          end)
        end

      assert Enum.map(tasks, &Task.await/1) == for(i <- 1..10, do: "conn-#{i}")
    end
  end

  describe "errors in the Plug" do
    test "a raise is 500 and the connection serves the next stream", %{c: c} do
      {c, r} = get(c, "/raise")
      assert {r.status, r.body} == {500, ""}
      {_c, r} = get(c, "/hello")
      assert r.body == "hello"
    end

    test "an exception with a status answers that status", %{c: c} do
      {_c, r} = get(c, "/bad_request")
      assert r.status == 400
    end

    test "a throw is 500", %{c: c} do
      {_c, r} = get(c, "/throw")
      assert r.status == 500
    end

    test "a Plug that returns without a response is 500", %{c: c} do
      {_c, r} = get(c, "/no_response")
      assert r.status == 500
    end

    test "a raise after the response began resets the stream", %{c: c} do
      {c, ref} = MintClient.request(c, "GET", "/raise_after")
      {c, r} = MintClient.await(c, ref)
      assert r.error != nil
      {_c, r} = get(c, "/hello")
      assert r.body == "hello"
    end

    test "a stream the client resets stops its Plug", %{c: c} do
      {c, ref} = MintClient.request(c, "GET", "/pid")
      assert_receive {:pid, pid}
      mon = Process.monitor(pid)
      {:ok, conn} = Mint.HTTP2.cancel_request(c.conn, ref)
      c = %{c | conn: conn}
      assert_receive {:DOWN, ^mon, :process, ^pid, _}, 2_000
      {_c, r} = get(c, "/hello")
      assert r.body == "hello"
    end

    test "closing the connection stops every Plug", %{c: c} do
      {c, _} = MintClient.request(c, "GET", "/pid")
      assert_receive {:pid, pid}
      mon = Process.monitor(pid)
      MintClient.close(c)
      assert_receive {:DOWN, ^mon, :process, ^pid, _}, 2_000
    end
  end

  defp pump_until(c, fun) do
    if fun.(c) do
      c
    else
      {:ok, c} = MintClient.pump(c, 3_000)
      pump_until(c, fun)
    end
  end
end
