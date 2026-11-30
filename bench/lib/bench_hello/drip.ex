defmodule BenchHello.Drip do
  @moduledoc """
  Send one request in 64-byte pieces and report server-side reductions.

  The client runs in this process. Reductions counted are every other
  process in the VM, so the handler, the acceptor, and the Plug are
  included and this process is not. A 1 ms pause between pieces gives
  the server a chance to observe each partial read. The same bytes and
  the same pause are used for every server.
  """

  @chunk 64
  @pause_ms 1
  @bytes 6692

  def measure(opts \\ []) do
    port = Keyword.get(opts, :port, String.to_integer(System.get_env("BENCH_PORT", "4017")))
    n = Keyword.get(opts, :n, 11)
    request = request()

    unless byte_size(request) == @bytes do
      raise "request is #{byte_size(request)} bytes, wanted #{@bytes}"
    end

    # One full-buffer request settles the server. A second full send is
    # the one-shot reduction count for the same bytes.
    _ = once(port, request, false)
    full = once(port, request, false)

    samples =
      for _ <- 1..n do
        once(port, request, true)
      end

    # Drop the first drip; it still pays first-request costs.
    samples = tl(samples)
    reds = Enum.map(samples, & &1.reductions)
    walls = Enum.map(samples, & &1.wall_us)

    %{
      bytes: @bytes,
      chunk: @chunk,
      pause_ms: @pause_ms,
      headers: header_count(request),
      n: length(samples),
      full_reductions: full.reductions,
      reductions_median: median(reds),
      reductions_min: Enum.min(reds),
      reductions_max: Enum.max(reds),
      wall_us_median: median(walls),
      top: samples |> Enum.max_by(& &1.reductions) |> Map.fetch!(:top)
    }
  end

  # A header block of exactly @bytes. Values stay under Cowboy's
  # default 4096-byte header-value limit, and the header count stays
  # under Cowboy's default of 100. The same bytes are sent to every
  # server.
  def request do
    prefix = "GET /drip HTTP/1.1\r\nhost: 127.0.0.1\r\n"
    rest = @bytes - byte_size(prefix) - 2
    bin = prefix <> headers(rest, 0) <> "\r\n"
    missing = @bytes - byte_size(bin)

    cond do
      missing == 0 ->
        bin

      missing > 0 ->
        binary_part(bin, 0, byte_size(bin) - 2) <> String.duplicate("a", missing) <> "\r\n"

      true ->
        raise "request grew past #{@bytes}: #{byte_size(bin)}"
    end
  end

  # `room` is the number of bytes still to fill before the blank line.
  # Each line is `x-NN: ` + value + CRLF. Values stay at most 160
  # bytes so the block stays under Bandit's default of 50 headers
  # (`max_header_count`) and Cowboy's default of 100, and a 64-byte
  # drip still crosses header boundaries.
  defp header_count(bin) do
    # The request line plus every header line. The blank line is not one.
    bin |> String.split("\r\n") |> Enum.count(fn line -> line != "" end)
  end

  defp headers(room, _i) when room <= 0, do: <<>>

  defp headers(room, i) do
    name = "x-" <> String.pad_leading(Integer.to_string(i), 2, "0") <> ": "
    # 2 bytes for this line's CRLF.
    value_len = min(160, room - byte_size(name) - 2)

    if value_len < 1 do
      <<>>
    else
      line = name <> String.duplicate("a", value_len) <> "\r\n"
      line <> headers(room - byte_size(line), i + 1)
    end
  end

  defp once(port, request, drip?) do
    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, nodelay: true], 5_000)

    before = snap()
    t0 = System.monotonic_time(:microsecond)
    send_request(sock, request, drip?)
    response = recv_all(sock, "")
    # Snapshot while the connection process is still alive. Closing
    # first lets a keep-alive handler exit and drops its reductions.
    after_snap = snap()
    wall = System.monotonic_time(:microsecond) - t0
    :gen_tcp.close(sock)

    unless String.contains?(response, "200") and String.contains?(response, "hello") do
      raise "bad response: #{inspect(binary_part(response, 0, min(byte_size(response), 200)))}"
    end

    {reductions, top} = delta(before, after_snap)

    %{reductions: reductions, wall_us: wall, top: top}
  end

  defp send_request(sock, request, false), do: :ok = :gen_tcp.send(sock, request)

  defp send_request(sock, request, true) do
    send_chunks(sock, request)
  end

  defp send_chunks(sock, <<>>), do: sock

  defp send_chunks(sock, bin) do
    n = min(@chunk, byte_size(bin))
    :ok = :gen_tcp.send(sock, binary_part(bin, 0, n))
    Process.sleep(@pause_ms)
    send_chunks(sock, binary_part(bin, n, byte_size(bin) - n))
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} ->
        acc = acc <> data
        if String.contains?(acc, "\r\n\r\nhello"), do: acc, else: recv_all(sock, acc)

      {:error, :closed} ->
        acc

      {:error, reason} ->
        shown = binary_part(acc, 0, min(byte_size(acc), 120))
        raise "recv failed: #{inspect(reason)} after #{inspect(shown)}"
    end
  end

  defp snap do
    me = self()

    for pid <- Process.list(),
        pid != me,
        info = Process.info(pid, [:reductions, :initial_call, :current_function]),
        info != nil,
        into: %{},
        do: {pid, {info[:reductions], info[:initial_call], info[:current_function]}}
  end

  defp delta(before, after_snap) do
    rows =
      Enum.flat_map(after_snap, fn {pid, {red, init, cur}} ->
        prev =
          case before do
            %{^pid => {n, _, _}} -> n
            _ -> 0
          end

        d = red - prev
        if d > 0, do: [{d, init, cur}], else: []
      end)

    total = Enum.reduce(rows, 0, fn {d, _, _}, n -> n + d end)
    top = rows |> Enum.sort_by(&elem(&1, 0), :desc) |> Enum.take(5)
    {total, top}
  end

  defp median(list) do
    s = Enum.sort(list)
    n = length(s)
    mid = div(n, 2)

    if rem(n, 2) == 1 do
      Enum.at(s, mid)
    else
      div(Enum.at(s, mid - 1) + Enum.at(s, mid), 2)
    end
  end
end
