defmodule BenchHello.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      case System.get_env("BENCH_MODE", "plug") do
        "plug" -> [plug_child()]
        "phoenix" -> [BenchHello.Endpoint]
        other -> raise "BENCH_MODE must be plug or phoenix, got #{other}"
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
  end

  defp plug_child do
    port = String.to_integer(System.get_env("BENCH_PORT", "4017"))
    ip = {127, 0, 0, 1}

    case System.get_env("BENCH_SERVER", "muro") do
      "muro" ->
        {MuroPlug, plug: BenchHello.Plug, scheme: :http, ip: ip, port: port}

      "bandit" ->
        {Bandit, plug: BenchHello.Plug, scheme: :http, ip: ip, port: port}

      "cowboy" ->
        {Plug.Cowboy, scheme: :http, plug: BenchHello.Plug, options: [ip: ip, port: port]}

      other ->
        raise "BENCH_SERVER must be muro, bandit, or cowboy, got #{other}"
    end
  end
end
