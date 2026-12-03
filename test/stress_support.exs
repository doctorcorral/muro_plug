defmodule MuroPlug.Stress do
  @moduledoc false
  # Shared pieces of the stress suite (test/stress_*_test.exs): a listener
  # that hands back its supervisor, deterministic payloads, polling
  # helpers (no fixed sleeps), and the "everything was cleaned up" check.

  import ExUnit.Assertions

  alias MuroPlug.{MintClient, TestCert}

  @doc """
  Start a listener on a free port. `scheme` is `:h2c`/`:ws`/`:plain`
  (cleartext) or `:h2`/`:wss`/`:tls` (TLS). Returns `%{pid, port, tls}`.
  """
  def serve(scheme, plug_opts \\ [], opts \\ []) do
    tls = scheme in [:h2, :wss, :tls]
    tls_opts = if tls, do: TestCert.server_options(), else: []

    pid =
      ExUnit.Callbacks.start_supervised!(
        {MuroPlug,
         Keyword.merge(
           [plug: {MuroPlug.StressApp, plug_opts}, port: 0, id: make_ref()],
           tls_opts ++ opts
         )}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    %{pid: pid, port: port, tls: tls}
  end

  @doc "A Mint HTTP/2 client (h2c prior knowledge, or h2 over TLS with ALPN)."
  def mint(%{port: port, tls: true}),
    do:
      MintClient.connect(
        port,
        scheme: :https,
        transport_opts: [cacertfile: TestCert.cacertfile(), verify: :verify_peer]
      )

  def mint(%{port: port}), do: MintClient.connect(port)

  @doc "A raw HTTP/2 client (`MuroPlug.H2Raw`)."
  def raw(%{port: port, tls: tls}, opts \\ []) do
    c = MuroPlug.H2Raw.connect(port, if(tls, do: [tls: []], else: []) ++ opts)

    # The client writes small frames back to back (WINDOW_UPDATEs); with
    # Nagle on, the second waits for a delayed ACK.
    :ok =
      case c.sock do
        {:tcp, s} -> :inet.setopts(s, nodelay: true)
        {:ssl, s} -> :ssl.setopts(s, nodelay: true)
      end

    c
  end

  @doc "An HTTP/1.1 socket (no ALPN over TLS), for `MuroPlug.TestClient`."
  def h1(%{port: port, tls: true}), do: MuroPlug.TestClient.connect_tls(port)
  def h1(%{port: port}), do: MuroPlug.TestClient.connect(port)

  @io_timeout 15_000

  @doc "Read one HTTP/1.1 response, waiting up to #{@io_timeout} ms for each part."
  def read(s, buf \\ <<>>), do: MuroPlug.TestClient.read(s, buf, timeout: @io_timeout)

  @doc "Connect and upgrade a WebSocket; returns `{socket, rest}`."
  def ws_connect(server, path \\ "/ws") do
    scheme = ws_scheme(server)
    s = MuroPlug.WSClient.open(server.port, scheme)
    {key, req} = MuroPlug.WSClient.upgrade_request(path)
    :ok = MuroPlug.TestClient.send_bytes(s, req)
    {:ok, resp, rest} = read(s)
    101 = resp.status

    true =
      MuroPlug.TestClient.header(resp, "sec-websocket-accept") == MuroPlug.WSClient.accept(key)

    {s, rest}
  end

  @doc "The server's close frame, `{code | nil, reason}` (frames before it are skipped)."
  def ws_close_frame(s, buf) do
    case MuroPlug.WSClient.recv(s, buf, @io_timeout) do
      {:ok, {true, :close, <<code::16, reason::binary>>, _, _}, _} -> {code, reason}
      {:ok, {true, :close, <<>>, _, _}, _} -> {nil, <<>>}
      {:ok, {_, _op, _, _, _}, rest} -> ws_close_frame(s, rest)
    end
  end

  @doc "The WebSocket scheme (`:ws` or `:wss`) of a server."
  def ws_scheme(%{tls: true}), do: :wss
  def ws_scheme(%{tls: false}), do: :ws

  ## Deterministic payloads

  @doc "`size` octets that depend only on `seed`."
  def pattern(_seed, 0), do: <<>>

  def pattern(seed, size) do
    block = for i <- 0..250, into: <<>>, do: <<rem(i * 31 + seed * 7 + rem(i, 13), 256)>>
    block |> :binary.copy(div(size, 251) + 1) |> binary_part(0, size)
  end

  def hash(bin),
    do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  ## Mint workloads

  @sizes [0, 1, 100, 16_383, 16_384, 16_385, 70_000, 200_000]

  # A request and the body it must get back.
  def spec({:bytes, seed, size}),
    do: {"GET", "/bytes/#{seed}/#{size}", nil, pattern(seed, size)}

  def spec({:stream, seed, chunks, size}) do
    expected = for i <- 1..chunks//1, into: <<>>, do: pattern(seed + i, size)
    {"GET", "/stream/#{seed}/#{chunks}/#{size}", nil, expected}
  end

  def spec({:hash, seed, size}) do
    body = pattern(seed, size)
    {"POST", "/hash", body, "#{size}:#{hash(body)}"}
  end

  def spec({:echo, seed, size}) do
    body = pattern(seed, size)
    {"POST", "/echo", body, body}
  end

  # Every stream of one connection is opened before any is read.
  def run_specs(c, specs) do
    {c, refs} =
      Enum.reduce(specs, {c, []}, fn s, {c, refs} ->
        {method, path, body, expected} = spec(s)
        {c, ref} = MuroPlug.MintClient.request(c, method, path, [], body)
        {c, [{ref, s, expected} | refs]}
      end)

    refs
    |> Enum.reverse()
    |> Enum.reduce(c, fn {ref, s, expected}, c ->
      {c, r} = MuroPlug.MintClient.await(c, ref)
      assert {r.status, r.error} == {200, nil}, "#{inspect(s)}: #{inspect(r)}"
      assert byte_size(r.body) == byte_size(expected), "#{inspect(s)} body size"
      assert r.body == expected, "#{inspect(s)} body"
      c
    end)
  end

  def mixed_specs(client, n) do
    for i <- 0..(n - 1) do
      seed = client * 1_000 + i
      size = Enum.at(@sizes, rem(i + client, length(@sizes)))

      case rem(i, 4) do
        0 -> {:bytes, seed, size}
        1 -> {:stream, seed, 3 + rem(i, 17), 1 + rem(size, 4_000)}
        2 -> {:hash, seed, size}
        3 -> {:echo, seed, rem(size, 70_001)}
      end
    end
  end

  ## Waiting

  @doc """
  Scales a client or iteration count by `STRESS_SCALE` (default 1), so the
  same tests can be run as a soak: `STRESS_SCALE=10 mix test --only stress`.
  """
  def scale(n), do: n * (System.get_env("STRESS_SCALE", "1") |> String.to_integer())

  @doc "Poll `fun` until it returns a truthy value (up to `timeout` ms)."
  def eventually(fun, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      v when v in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("condition not met in time")
        else
          Process.sleep(5)
          poll(fun, deadline)
        end

      v ->
        v
    end
  end

  @doc "Every `{:stress_pid, kind, pid}` the Plug or WebSock reported so far."
  def reported(kind \\ :any, acc \\ []) do
    receive do
      {:stress_pid, k, pid} when kind == :any or kind == k -> reported(kind, [{k, pid} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @doc "Wait for `n` reports of `kind` (a worker or WebSocket that has started)."
  def await_reports(kind, n), do: await_reports(kind, n, [])

  defp await_reports(_kind, 0, acc), do: Enum.reverse(acc)

  defp await_reports(kind, n, acc) do
    receive do
      {:stress_pid, ^kind, pid} -> await_reports(kind, n - 1, [pid | acc])
    after
      10_000 -> flunk("#{n} more #{kind} reports expected")
    end
  end

  @doc """
  What a listener owes when a test's traffic is over: every process the
  Plug or WebSock reported has exited (and `terminate/2` ran once for each
  WebSocket), the listener holds no connection, and it still serves.
  `ws: n` waits for `n` WebSocket reports first.
  """
  def settle(server, opts \\ []) do
    first = if n = Keyword.get(opts, :ws), do: await_reports(:ws, n), else: []
    reports = reported()
    ws = first ++ for {:ws, pid} <- reports, do: pid
    others = for {kind, pid} <- reports, kind != :ws, do: pid

    seen = await_terminated(ws, %{})
    assert Enum.all?(ws, &(length(seen[&1]) == 1)), "terminate/2 runs once per socket"
    assert_clean(server, ws ++ others)
    assert_serving(server)
  end

  defp await_terminated(pids, seen) do
    if Enum.all?(pids, &Map.has_key?(seen, &1)) do
      seen
    else
      receive do
        {:stress_terminate, pid, reason} ->
          await_terminated(pids, Map.update(seen, pid, [reason], &[reason | &1]))
      after
        10_000 -> flunk("no terminate/2 for #{length(pids) - map_size(seen)} sockets")
      end
    end
  end

  @doc """
  After a burst: every reported process is gone, the listener holds no
  connection, and each of `protocols` still gets served.
  """
  def assert_clean(server, pids) do
    eventually(fn -> Enum.all?(pids, &(not Process.alive?(&1))) end)
    eventually(fn -> ThousandIsland.connection_pids(server.pid) == {:ok, []} end)
    assert Process.alive?(server.pid)
  end

  @doc "A plain HTTP/1.1 GET and an HTTP/2 GET both answer on the listener."
  def assert_serving(server) do
    s = h1(server)
    :ok = MuroPlug.TestClient.send_bytes(s, "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert {:ok, %{status: 200, body: "hello"}, ""} = read(s)
    MuroPlug.TestClient.close(s)

    c = mint(server)
    {c, ref} = MintClient.request(c, "GET", "/hello")
    {c, r} = MintClient.await(c, ref)
    assert {r.status, r.body} == {200, "hello"}
    MintClient.close(c)
  end

  @doc """
  Read frames from a raw HTTP/2 client until every stream in `sids` has
  ended or been reset. DATA is acknowledged per frame unless
  `auto_window: false`. Returns `{%{sid => %{status, body}}, c}`.
  """
  def collect(c, sids, opts \\ []) do
    ack? = Keyword.get(opts, :auto_window, true)
    do_collect(c, MapSet.new(sids), %{}, ack?)
  end

  defp do_collect(c, pending, acc, ack?) do
    if MapSet.size(pending) == 0 do
      {acc, c}
    else
      case MuroPlug.H2Raw.next(c, 10_000) do
        {{:headers, flags, sid, fields}, c} ->
          {_, status} = List.keyfind(fields, ":status", 0, {nil, nil})
          acc = Map.update(acc, sid, %{status: status, body: []}, &%{&1 | status: status})
          do_collect(c, done(pending, sid, flags), acc, ack?)

        {{:data, flags, sid, payload}, c} ->
          if ack? and byte_size(payload) > 0 do
            MuroPlug.H2Raw.window_update(c, 0, byte_size(payload))
            MuroPlug.H2Raw.window_update(c, sid, byte_size(payload))
          end

          acc =
            Map.update(
              acc,
              sid,
              %{status: nil, body: [payload]},
              &%{&1 | body: [&1.body, payload]}
            )

          do_collect(c, done(pending, sid, flags), acc, ack?)

        {{:rst_stream, _, sid, <<code::32>>}, c} ->
          acc = Map.put(acc, sid, %{rst: code})
          do_collect(c, MapSet.delete(pending, sid), acc, ack?)

        {{:goaway, _, _, _} = f, _c} ->
          flunk("unexpected #{inspect(f)}")

        {other, _c} when other in [:closed, :timeout] ->
          flunk("connection #{other} with #{MapSet.size(pending)} streams pending")

        {_other, c} ->
          do_collect(c, pending, acc, ack?)
      end
    end
  end

  defp done(pending, sid, flags),
    do: if(Bitwise.band(flags, 1) != 0, do: MapSet.delete(pending, sid), else: pending)

  @doc "A collected stream's body as one binary."
  def body(%{body: body}), do: IO.iodata_to_binary(body)

  @doc "The pids linked to `pid`, sorted (a connection's workers and its owner)."
  def linked(pid) do
    {:links, links} = Process.info(pid, :links)
    links |> Enum.filter(&is_pid/1) |> Enum.sort()
  end

  @doc """
  Wait until an HTTP/2 connection process holds no stream and no worker:
  the session's tables and the protocol's stream table are all empty.
  """
  def assert_h2_idle(handler) do
    eventually(fn ->
      {_socket, %MuroPlug.H2.Session{} = s} = :sys.get_state(handler)
      s.workers == %{} and s.sids == %{} and MuroPlug.H2.Connection.active(s.conn) == 0
    end)
  end

  @doc "The single connection process of `server`."
  def only_connection(server) do
    eventually(fn ->
      case ThousandIsland.connection_pids(server.pid) do
        {:ok, [pid]} -> pid
        _ -> nil
      end
    end)
  end
end

defmodule MuroPlug.StressApp do
  @moduledoc false
  # The Plug the stress suite serves: deterministic bodies and streams,
  # hashes of what was uploaded, an echo of the request's `x-` headers,
  # routes that park (so a test can cancel them), and a Phoenix
  # Channel / LiveView-style WebSocket at /ws.

  import Plug.Conn

  alias MuroPlug.Stress

  def init(opts), do: opts

  def call(conn, opts), do: route(conn.method, conn.path_info, conn, Map.new(opts))

  defp route(_, ["hello"], conn, _), do: send_resp(conn, 200, "hello")

  # GET /bytes/:seed/:size
  defp route(_, ["bytes", seed, size], conn, _),
    do: send_resp(conn, 200, Stress.pattern(int(seed), int(size)))

  # GET /stream/:seed/:chunks/:size: send_chunked, one chunk each.
  defp route(_, ["stream", seed, chunks, size], conn, _) do
    conn = send_chunked(conn, 200)

    Enum.reduce(1..int(chunks)//1, conn, fn i, conn ->
      {:ok, conn} = chunk(conn, Stress.pattern(int(seed) + i, int(size)))
      conn
    end)
  end

  # POST /hash: "<size>:<hash>" of the request body.
  defp route(_, ["hash"], conn, _) do
    {body, conn} = read_all(conn)
    send_resp(conn, 200, Integer.to_string(byte_size(body)) <> ":" <> Stress.hash(body))
  end

  defp route(_, ["echo"], conn, _) do
    {body, conn} = read_all(conn)
    send_resp(conn, 200, body)
  end

  # The request's `x-` headers, sorted, one per line.
  defp route(_, ["headers"], conn, _) do
    lines = for {"x-" <> _ = k, v} <- conn.req_headers, do: k <> ": " <> v
    send_resp(conn, 200, lines |> Enum.sort() |> Enum.join("\n"))
  end

  # Parks until it is cancelled (or, failing that, for 30 s).
  defp route(_, ["hold"], conn, opts) do
    send(opts.test, {:stress_pid, :hold, self()})
    receive do: (:never -> :ok), after: (30_000 -> :ok)
    send_resp(conn, 200, "late")
  end

  # Chunks until the peer is gone.
  defp route(_, ["endless"], conn, opts) do
    send(opts.test, {:stress_pid, :endless, self()})
    endless(send_chunked(conn, 200), 0)
  end

  # Waits on a request body that never completes.
  defp route(_, ["upload_wait"], conn, opts) do
    send(opts.test, {:stress_pid, :upload, self()})
    {body, conn} = read_all(conn)
    send_resp(conn, 200, Integer.to_string(byte_size(body)))
  end

  defp route(_, ["ws"], conn, opts) do
    WebSockAdapter.upgrade(conn, MuroPlug.StressLive, %{test: opts.test}, ws_options(opts))
  end

  defp route(m, path, conn, _), do: send_resp(conn, 404, "#{m} /#{Enum.join(path, "/")}")

  defp ws_options(opts), do: Map.get(opts, :ws, [])

  defp endless(conn, n) when n < 100_000 do
    case chunk(conn, Stress.pattern(1, 4096)) do
      {:ok, conn} -> endless(conn, n + 1)
      {:error, _} -> conn
    end
  end

  defp endless(conn, _), do: conn

  def read_all(conn, acc \\ []) do
    case read_body(conn, length: 1_000_000) do
      {:ok, data, conn} -> {IO.iodata_to_binary([acc, data]), conn}
      {:more, data, conn} -> read_all(conn, [acc, data])
    end
  end

  defp int(s), do: String.to_integer(s)
end

defmodule MuroPlug.StressLive do
  @moduledoc false
  # A LiveView / Phoenix Channel-style WebSock: v2 JSON frames
  # `[join_ref, ref, topic, event, payload]`, a stateful counter, and
  # diffs pushed back (in reply to events, in bursts, and later from a
  # process message). Binary frames answer with their size and SHA-256.

  @behaviour WebSock

  alias MuroPlug.Stress

  @impl true
  def init(%{test: test} = state) do
    send(test, {:stress_pid, :ws, self()})
    {:ok, Map.merge(state, %{count: 0, rev: 0, topic: nil})}
  end

  @impl true
  def handle_in({text, opcode: :text}, state) do
    [jr, ref, topic, event, payload] = JSON.decode!(text)
    event(event, payload, {jr, ref, topic}, state)
  end

  def handle_in({data, opcode: :binary}, state) do
    sha = :crypto.hash(:sha256, data)
    {:push, {:binary, <<byte_size(data)::32, sha::binary>>}, state}
  end

  @impl true
  def handle_info({:apply, by, {jr, _ref, topic}}, state) do
    {count, rev} = {state.count + by, state.rev + 1}
    msg = [jr, nil, topic, "diff", %{"0" => Integer.to_string(count), "r" => rev}]
    {:push, {:text, JSON.encode!(msg)}, %{state | count: count, rev: rev}}
  end

  def handle_info(_other, state), do: {:ok, state}

  @impl true
  def terminate(reason, %{test: test}) do
    send(test, {:stress_terminate, self(), reason})
    :ok
  end

  defp event("phx_join", _payload, {jr, ref, topic}, state) do
    rendered = %{"0" => Integer.to_string(state.count), "s" => ["<p>", "</p>"]}
    reply = ok(jr, ref, topic, %{"rendered" => rendered})
    {:push, {:text, reply}, %{state | topic: topic}}
  end

  defp event("heartbeat", _payload, {jr, ref, topic}, state),
    do: {:push, {:text, ok(jr, ref, topic, %{})}, state}

  # phx-click with a value: the reply carries the diff.
  defp event("event", %{"event" => "inc", "value" => %{"by" => by}}, {jr, ref, topic}, state) do
    {count, rev} = {state.count + by, state.rev + 1}
    diff = %{"diff" => %{"0" => Integer.to_string(count), "r" => rev}}
    {:push, {:text, ok(jr, ref, topic, diff)}, %{state | count: count, rev: rev}}
  end

  # The reply first, the diff afterwards from a process message.
  defp event("event", %{"event" => "inc_later", "value" => %{"by" => by}}, ids, state) do
    {jr, ref, topic} = ids
    send(self(), {:apply, by, ids})
    {:push, {:text, ok(jr, ref, topic, %{})}, state}
  end

  # `n` diffs pushed in one go, then the reply.
  defp event("event", %{"event" => "burst", "value" => %{"n" => n}}, ids, state) do
    {jr, ref, topic} = ids

    {frames, state} =
      Enum.map_reduce(1..n//1, state, fn _, st ->
        {count, rev} = {st.count + 1, st.rev + 1}
        msg = [jr, nil, topic, "diff", %{"0" => Integer.to_string(count), "r" => rev}]
        {{:text, JSON.encode!(msg)}, %{st | count: count, rev: rev}}
      end)

    {:push, frames ++ [{:text, ok(jr, ref, topic, %{"burst" => n})}], state}
  end

  # A large payload comes in; its size and hash go back.
  defp event("event", %{"event" => "upload", "value" => %{"blob" => blob}}, ids, state) do
    {jr, ref, topic} = ids
    reply = ok(jr, ref, topic, %{"size" => byte_size(blob), "hash" => Stress.hash(blob)})
    {:push, {:text, reply}, state}
  end

  # A large payload goes out: `size` octets of `Stress.pattern(seed, size)`.
  defp event("event", %{"event" => "download", "value" => v}, ids, state) do
    {jr, ref, topic} = ids
    blob = Stress.pattern(v["seed"], v["size"])

    frames =
      if v["binary"],
        do: [{:binary, blob}, {:text, ok(jr, ref, topic, %{"size" => byte_size(blob)})}],
        else: [{:text, JSON.encode!([jr, ref, topic, "blob", %{"blob" => Base.encode64(blob)}])}]

    {:push, frames, state}
  end

  defp event("event", %{"event" => "count"}, {jr, ref, topic}, state),
    do: {:push, {:text, ok(jr, ref, topic, %{"count" => state.count})}, state}

  defp ok(jr, ref, topic, response),
    do: JSON.encode!([jr, ref, topic, "phx_reply", %{"status" => "ok", "response" => response}])
end

defmodule MuroPlug.StressWS do
  @moduledoc false
  # A small stateful WebSocket client for the stress suite: the socket,
  # what was read past the last frame, and the next ref. It speaks the
  # Phoenix v2 JSON message shape `MuroPlug.StressLive` answers.

  import ExUnit.Assertions

  alias MuroPlug.{Stress, TestClient, WSClient}

  def open(server) do
    {s, rest} = Stress.ws_connect(server)
    %{s: s, buf: rest, ref: 0}
  end

  def send_json(conn, term) do
    :ok = WSClient.send_frame(conn.s, :text, JSON.encode!(term))
    conn
  end

  # The next frame, which must be whole: `{{op, payload}, conn}`.
  def frame(conn) do
    {:ok, {true, op, payload, _, 0}, rest} = WSClient.recv(conn.s, conn.buf, 10_000)
    {{op, payload}, %{conn | buf: rest}}
  end

  def json(conn) do
    {{:text, text}, conn} = frame(conn)
    {JSON.decode!(text), conn}
  end

  def join(conn, topic) do
    ref = Integer.to_string(conn.ref + 1)
    conn = send_json(conn, ["1", ref, topic, "phx_join", %{}])
    {["1", ^ref, ^topic, "phx_reply", %{"status" => "ok", "response" => resp}], conn} = json(conn)
    {resp, %{conn | ref: conn.ref + 1}}
  end

  # Send an event; returns the conn and the ref to look for in the reply.
  def event(conn, topic, event, value) do
    ref = Integer.to_string(conn.ref + 1)

    payload = %{"type" => "click", "event" => event, "value" => value}
    conn = send_json(conn, ["1", ref, topic, "event", payload])
    {ref, %{conn | ref: conn.ref + 1}}
  end

  def reply(conn, ref, topic) do
    {["1", ^ref, ^topic, "phx_reply", %{"status" => "ok", "response" => resp}], conn} = json(conn)
    {resp, conn}
  end

  def diff(conn, topic) do
    {["1", nil, ^topic, "diff", %{"0" => count, "r" => _rev}], conn} = json(conn)
    {String.to_integer(count), conn}
  end

  def close(conn) do
    :ok = WSClient.send_frame(conn.s, :close, <<1000::16>>)
    assert {1000, ""} = Stress.ws_close_frame(conn.s, conn.buf)
    TestClient.close(conn.s)
  end

  # One LiveView session: a cycle of six kinds of event, `rounds` times.
  def session(server, id, rounds) do
    topic = "lv:#{id}"
    conn = open(server)
    {%{"rendered" => %{"0" => "0"}}, conn} = join(conn, topic)

    {total, conn} =
      Enum.reduce(0..(rounds * 6 - 1), {0, conn}, fn i, {total, conn} ->
        by = rem(i * 7, 13) + 1

        case rem(i, 6) do
          0 ->
            {ref, conn} = event(conn, topic, "inc", %{"by" => by})
            {%{"diff" => %{"0" => count}}, conn} = reply(conn, ref, topic)
            assert count == Integer.to_string(total + by)
            {total + by, conn}

          1 ->
            # PING ahead of the event: the PONG comes first.
            :ok = WSClient.send_frame(conn.s, :ping, "k#{i}")
            {ref, conn} = event(conn, topic, "inc", %{"by" => by})
            {{:pong, pong}, conn} = frame(conn)
            assert pong == "k#{i}"
            {%{"diff" => %{"0" => count}}, conn} = reply(conn, ref, topic)
            assert count == Integer.to_string(total + by)
            {total + by, conn}

          2 ->
            # The reply, then the diff the process message produced.
            {ref, conn} = event(conn, topic, "inc_later", %{"by" => by})
            {%{}, conn} = reply(conn, ref, topic)
            {count, conn} = diff(conn, topic)
            assert count == total + by
            {total + by, conn}

          3 ->
            {ref, conn} = event(conn, topic, "burst", %{"n" => 5})

            conn =
              Enum.reduce(1..5, conn, fn k, conn ->
                {count, conn} = diff(conn, topic)
                assert count == total + k
                conn
              end)

            {%{"burst" => 5}, conn} = reply(conn, ref, topic)
            {total + 5, conn}

          4 ->
            ref = Integer.to_string(conn.ref + 1)
            conn = send_json(conn, [nil, ref, "phoenix", "heartbeat", %{}])
            {[nil, ^ref, "phoenix", "phx_reply", %{"status" => "ok"}], conn} = json(conn)
            {total, %{conn | ref: conn.ref + 1}}

          5 ->
            blob = Base.encode64(Stress.pattern(i, 500 + i * 13))
            {ref, conn} = event(conn, topic, "upload", %{"blob" => blob})
            {%{"size" => size, "hash" => hash}, conn} = reply(conn, ref, topic)
            assert {size, hash} == {byte_size(blob), Stress.hash(blob)}
            {total, conn}
        end
      end)

    {ref, conn} = event(conn, topic, "count", nil)
    {%{"count" => ^total}, conn} = reply(conn, ref, topic)
    close(conn)
    total
  end
end
