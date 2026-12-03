defmodule MuroPlug.H2.Session do
  @moduledoc false
  # An HTTP/2 connection inside the Thousand Island handler process.
  #
  # The handler process owns the socket and a `MuroPlug.H2.Connection`
  # (the pure protocol value). This module is the glue between the two:
  #
  #   * bytes from the socket go in, the bytes the connection queued are
  #     written, in the same turn;
  #   * a request event starts a `MuroPlug.H2.Worker` (linked), request
  #     body events are forwarded to it, a cancel stops it;
  #   * a worker's response write (`{:muro_h2, :send, ...}`) is applied to
  #     the connection, and the worker is answered once the frames are
  #     written (so a slow peer slows the worker that streams to it);
  #   * a worker's exit is told to the connection, which resets the
  #     stream if its response was not complete;
  #   * an idle timer closes a connection with no traffic and no streams.

  alias MuroPlug.H2.{Connection, Worker}
  alias ThousandIsland.Socket

  defstruct [
    :conn,
    :socket,
    :plug,
    :scheme,
    :peer,
    :sock,
    :idle,
    :timer,
    :seen,
    workers: %{},
    sids: %{}
  ]

  @type t :: %__MODULE__{}

  @doc "A session for a connection whose first bytes (if any) are `data`."
  @spec start(Socket.t(), map(), binary()) :: {:continue | :close, t()}
  def start(socket, opts, data) do
    cfg = Map.merge(%{idle: opts.idle_timeout}, Map.new(opts.http2))

    session = %__MODULE__{
      conn: Connection.new(Map.drop(cfg, [:idle])),
      socket: socket,
      plug: opts.plug,
      scheme: opts.scheme,
      peer: opts.peer,
      sock: opts.sock,
      idle: cfg.idle,
      seen: now()
    }

    session = arm(session)

    case flush(socket, session) do
      {:continue, session} when data != <<>> -> handle_data(data, socket, session)
      other -> other
    end
  end

  @doc "Bytes from the socket."
  @spec handle_data(binary(), Socket.t(), t()) :: {:continue | :close, t()}
  def handle_data(data, socket, %__MODULE__{} = s) do
    flush(socket, %{s | conn: Connection.input(s.conn, data), seen: now()})
  end

  @doc "A process message: a worker's call, a worker's exit, or the idle timer."
  @spec handle_info(term(), Socket.t(), t()) :: {:noreply | :close, t()}
  def handle_info({:muro_h2, :send, from, sid, headers, data}, socket, s),
    do: noreply(socket, %{s | conn: Connection.respond(s.conn, sid, headers, data, from)})

  def handle_info({:muro_h2, :consumed, sid, n}, socket, s),
    do: noreply(socket, %{s | conn: Connection.consumed(s.conn, sid, n)})

  def handle_info({:muro_h2, :reset, sid, code}, socket, s),
    do: noreply(socket, %{s | conn: Connection.reset(s.conn, sid, code)})

  def handle_info({:EXIT, pid, reason}, socket, s) do
    case Map.pop(s.sids, pid) do
      {nil, _} ->
        {:noreply, s}

      {sid, sids} ->
        s = %{s | sids: sids, workers: Map.delete(s.workers, sid)}
        noreply(socket, %{s | conn: Connection.worker_exit(s.conn, sid, reason)})
    end
  end

  def handle_info({:muro_h2_idle, ref}, socket, %__MODULE__{timer: {_, ref}} = s) do
    quiet = now() - s.seen

    cond do
      Connection.active(s.conn) > 0 or quiet < s.idle ->
        {:noreply, arm(%{s | timer: nil})}

      true ->
        socket |> flush(%{s | conn: Connection.shutdown(s.conn)}) |> as_info()
    end
  end

  def handle_info(_other, _socket, s), do: {:noreply, s}

  @doc "The server is stopping: GOAWAY, written if the socket still takes it."
  @spec handle_shutdown(Socket.t(), t()) :: :ok
  def handle_shutdown(socket, %__MODULE__{} = s) do
    _ = flush(socket, %{s | conn: Connection.shutdown(s.conn)})
    :ok
  end

  @doc "The connection is over: stop the workers."
  @spec terminate(t()) :: :ok
  def terminate(%__MODULE__{workers: workers}) do
    for {_sid, pid} <- workers, do: Process.exit(pid, {:shutdown, :closed})
    :ok
  end

  defp noreply(socket, s), do: socket |> flush(s) |> as_info()

  defp as_info({:continue, s}), do: {:noreply, s}
  defp as_info({:close, s}), do: {:close, s}

  ## Writing what the connection owes

  # Write the queue, answer the workers waiting on it, act on events, and
  # go again if the connection stopped for a full queue.
  defp flush(socket, %__MODULE__{} = s) do
    {events, conn} = Connection.take_events(s.conn)
    {out, conn} = Connection.take_out(conn)
    {replies, s} = apply_events(events, [], %{s | conn: conn})

    # Every queued frame has at least its 9-octet header, so an empty
    # queue is the only empty write.
    wrote = out != []
    result = if wrote, do: Socket.send(socket, out), else: :ok
    reply(replies, result)

    cond do
      result != :ok ->
        {:close, s}

      Connection.paused?(s.conn) ->
        flush(socket, %{s | conn: Connection.resume(s.conn), seen: now()})

      true ->
        s = if wrote, do: %{s | seen: now()}, else: s

        # Events the workers' calls produced while this turn ran are
        # picked up on the next message; only a drained connection that
        # is closing ends here.
        if Connection.closing?(s.conn) and drained?(s.conn) do
          linger(socket)
          {:close, s}
        else
          more(socket, s)
        end
    end
  end

  # Closing a socket that still has unread data resets the connection,
  # and a reset can discard the GOAWAY (or a response) the peer has not
  # read yet. That also happens after a GOAWAY the peer sent, when it
  # sent a frame behind it (RFC 9113 6.8 allows that). So whenever the
  # connection ends here, the write side is shut, and what the peer is
  # still sending is read for a moment (at most half a second) before
  # the close.
  defp linger(socket) do
    _ = Socket.shutdown(socket, :write)
    linger_read(socket, 5)
  end

  defp linger_read(_socket, 0), do: :ok

  defp linger_read(socket, n) do
    case Socket.recv(socket, 0, 100) do
      {:ok, _} -> linger_read(socket, n - 1)
      {:error, _} -> :ok
    end
  end

  # A connection error (GOAWAY with a code) ends the connection at once;
  # a graceful end waits for the streams still in the table.
  defp drained?(conn), do: conn.goaway not in [nil, 0] or Connection.active(conn) == 0

  # Take what the last step produced: nothing in the queue or the events
  # means the turn is done.
  defp more(socket, s) do
    if s.conn.events == [] and s.conn.out == [], do: {:continue, s}, else: flush(socket, s)
  end

  # Act on every event but the replies, in order; the replies wait for
  # the write and come back oldest first.
  defp apply_events([], replies, s), do: {:lists.reverse(replies), s}

  defp apply_events([{:reply, _, _} = r | rest], replies, s),
    do: apply_events(rest, [r | replies], s)

  defp apply_events([ev | rest], replies, s), do: apply_events(rest, replies, event(ev, s))

  defp reply(replies, result) do
    for {:reply, {pid, ref}, answer} <- replies do
      send(pid, {ref, if(result == :ok, do: answer, else: {:error, :closed})})
    end

    :ok
  end

  defp event({:request, req}, s) do
    pid =
      Worker.start(%{
        req: req,
        plug: s.plug,
        scheme: s.scheme,
        peer: s.peer,
        sock: s.sock,
        session: self(),
        socket: s.socket
      })

    %{s | workers: Map.put(s.workers, req.sid, pid), sids: Map.put(s.sids, pid, req.sid)}
  end

  defp event({:body, sid, msg}, s) do
    with pid when is_pid(pid) <- Map.get(s.workers, sid), do: send(pid, {:muro_h2_body, sid, msg})
    s
  end

  defp event({:cancel, sid}, s) do
    with pid when is_pid(pid) <- Map.get(s.workers, sid),
         do: Process.exit(pid, {:shutdown, :stream_reset})

    s
  end

  ## The idle timer

  defp arm(%__MODULE__{idle: :infinity} = s), do: s

  defp arm(%__MODULE__{} = s) do
    ref = make_ref()
    left = max(s.idle - (now() - s.seen), 0)
    %{s | timer: {Process.send_after(self(), {:muro_h2_idle, ref}, left), ref}}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
