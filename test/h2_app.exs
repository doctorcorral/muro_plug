defmodule MuroPlug.H2App do
  @moduledoc false
  # The Plug the HTTP/2 tests serve. `opts[:test]` is the test process:
  # a route that must be steered tells it with a message and waits for
  # `:go`.

  import Plug.Conn

  @big 2_621_440

  def init(opts), do: opts

  def call(conn, opts), do: route(conn.method, conn.path_info, conn, opts)

  defp route(_, ["hello"], conn, _), do: send_resp(conn, 200, "hello")

  defp route(_, ["info"], conn, _) do
    %{address: addr} = get_peer_data(conn)

    send_resp(
      conn,
      200,
      "#{conn.method} #{conn.scheme} #{conn.host}:#{conn.port} #{get_http_protocol(conn)} " <>
        "#{conn.request_path}?#{conn.query_string} #{:inet.ntoa(addr)} #{conn.remote_ip |> :inet.ntoa()}"
    )
  end

  defp route(_, ["headers"], conn, _) do
    body = conn.req_headers |> Enum.map(fn {k, v} -> "#{k}: #{v}" end) |> Enum.join("\n")
    send_resp(conn, 200, body)
  end

  defp route(_, ["echo"], conn, _) do
    {body, conn} = read_all(conn)

    conn
    |> put_resp_header("x-len", Integer.to_string(byte_size(body)))
    |> send_resp(200, body)
  end

  defp route(_, ["hash"], conn, _) do
    {body, conn} = read_all(conn)
    send_resp(conn, 200, Integer.to_string(byte_size(body)) <> ":" <> hash(body))
  end

  defp route(_, ["resp_headers"], conn, _) do
    conn
    |> put_resp_header("x-Mixed-Case", "kept")
    |> put_resp_header("connection", "close")
    |> put_resp_header("keep-alive", "timeout=5")
    |> put_resp_header("transfer-encoding", "chunked")
    |> put_resp_header("upgrade", "h2c")
    |> put_resp_header("proxy-connection", "x")
    |> prepend_resp_headers([{"set-cookie", "a=1"}, {"set-cookie", "b=2"}])
    |> send_resp(200, "headers")
  end

  defp route(_, ["big_header"], conn, _) do
    conn |> put_resp_header("x-big", String.duplicate("a", 40_000)) |> send_resp(200, "ok")
  end

  defp route(_, ["status", code], conn, _),
    do: send_resp(conn, String.to_integer(code), "ignored body")

  defp route(_, ["empty"], conn, _), do: send_resp(conn, 200, "")

  defp route(_, ["chunks"], conn, _) do
    conn = send_chunked(conn, 200)
    {:ok, conn} = chunk(conn, "one,")
    {:ok, conn} = chunk(conn, "")
    {:ok, conn} = chunk(conn, ["two", ?,, "three"])
    conn
  end

  # Sends a chunk, tells the test, and waits for `:go` before the next.
  defp route(_, ["slow_chunks"], conn, opts) do
    conn = send_chunked(conn, 200)
    {:ok, conn} = chunk(conn, "first,")
    send(opts[:test], {:slow, self()})
    receive do: (:go -> :ok), after: (5_000 -> raise "no go")
    {:ok, conn} = chunk(conn, "second")
    conn
  end

  defp route(_, ["hold", name], conn, opts) do
    send(opts[:test], {:hold, name, self()})
    receive do: (:go -> :ok), after: (5_000 -> raise "no go")
    send_resp(conn, 200, name)
  end

  # The Plug does not read the body until told to.
  defp route(_, ["read_wait"], conn, opts) do
    send(opts[:test], {:read_wait, self()})
    receive do: (:read -> :ok), after: (5_000 -> raise "no read")
    {body, conn} = read_all(conn)
    send_resp(conn, 200, Integer.to_string(byte_size(body)))
  end

  defp route(_, ["pid"], conn, opts) do
    send(opts[:test], {:pid, self()})
    receive do: (:never -> :ok), after: (10_000 -> :ok)
    send_resp(conn, 200, "late")
  end

  defp route(_, ["file"], conn, _), do: send_file(conn, 200, __ENV__.file, 0, 100)
  defp route(_, ["file_204"], conn, _), do: send_file(conn, 204, __ENV__.file, 0, 100)
  defp route(_, ["file_304"], conn, _), do: send_file(conn, 304, __ENV__.file, 0, 100)
  defp route(_, ["file_off"], conn, _), do: send_file(conn, 200, __ENV__.file, 10, :all)
  defp route(_, ["file_past"], conn, _), do: send_file(conn, 200, __ENV__.file, 10_000_000, :all)
  defp route(_, ["big"], conn, opts), do: send_file(conn, 200, opts[:big], 0, :all)
  defp route(_, ["big_mid"], conn, opts), do: send_file(conn, 200, opts[:big], 7, 1_500_000)
  defp route(_, ["big_body"], conn, opts), do: send_resp(conn, 200, File.read!(opts[:big]))

  defp route(_, ["hints"], conn, _) do
    conn
    |> inform!(103, [{"link", "</a.css>; rel=preload"}])
    |> send_resp(200, "after hints")
  end

  defp route(_, ["raise"], _conn, _), do: raise("boom")
  defp route(_, ["bad_request"], _conn, _), do: raise(Plug.BadRequestError)
  defp route(_, ["throw"], _conn, _), do: throw(:ball)
  defp route(_, ["no_response"], conn, _), do: conn

  defp route(_, ["raise_after"], conn, _) do
    conn = send_chunked(conn, 200)
    {:ok, _conn} = chunk(conn, "partial")
    raise "after the response began"
  end

  defp route(_, ["upgrade"], conn, _) do
    conn
    |> upgrade_adapter(:websocket, {__MODULE__, [], %{}})
    |> send_resp(200, "not reached")
  end

  defp route(_, ["ssl"], conn, _), do: send_resp(conn, 200, inspect(get_ssl_data(conn) != nil))

  defp route(m, path, conn, _), do: send_resp(conn, 200, "#{m} /#{Enum.join(path, "/")}")

  def read_all(conn, acc \\ []) do
    case read_body(conn, length: 100_000) do
      {:ok, data, conn} -> {IO.iodata_to_binary([acc, data]), conn}
      {:more, data, conn} -> read_all(conn, [acc, data])
    end
  end

  def hash(b),
    do: :crypto.hash(:sha256, b) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  def big_size, do: @big
end
