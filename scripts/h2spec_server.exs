# The server scripts/h2spec.sh runs h2spec against: one TLS listener
# (ALPN "h2") and one plaintext listener (h2c with prior knowledge), both
# on ephemeral ports of 127.0.0.1.
#
# usage: mix run --no-halt scripts/h2spec_server.exs CERTFILE KEYFILE
#
# Prints `listening tls PORT` and `listening h2c PORT` once both accept.

defmodule H2specApp do
  @moduledoc false
  import Plug.Conn

  def init(opts), do: opts

  # Reads any request body, then answers 200 with a small body.
  def call(conn, _opts) do
    {:ok, _body, conn} = read_body(conn)
    send_resp(conn, 200, "ok")
  end
end

[certfile, keyfile] = System.argv()

# Unlinked, so the listeners outlive this script and `--no-halt` holds the
# VM open.
{:ok, sup} = Supervisor.start_link([], strategy: :one_for_one, name: H2specSup)
Process.unlink(sup)

listen = fn opts ->
  {:ok, pid} =
    Supervisor.start_child(
      sup,
      MuroPlug.child_spec(
        [plug: H2specApp, ip: {127, 0, 0, 1}, port: 0, idle_timeout: 5_000] ++ opts
      )
    )

  {:ok, {_, port}} = ThousandIsland.listener_info(pid)
  port
end

tls = listen.(scheme: :https, certfile: certfile, keyfile: keyfile, id: :tls)
h2c = listen.(id: :h2c)

IO.puts("listening tls #{tls}")
IO.puts("listening h2c #{h2c}")
