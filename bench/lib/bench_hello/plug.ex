defmodule BenchHello.Plug do
  @moduledoc """
  The hello-world Plug every server in this bench answers with.
  """

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "text/plain; charset=utf-8")
    |> Plug.Conn.send_resp(200, "hello")
  end
end
