import Config

port = String.to_integer(System.get_env("BENCH_PORT", "4017"))

adapter =
  case System.get_env("BENCH_SERVER", "muro") do
    "muro" -> MuroPlug.PhoenixAdapter
    "bandit" -> Bandit.PhoenixAdapter
    "cowboy" -> Phoenix.Endpoint.Cowboy2Adapter
    other -> raise "BENCH_SERVER must be muro, bandit, or cowboy, got #{other}"
  end

# One endpoint, three adapters. Plug mode does not start this endpoint.
config :bench_hello, BenchHello.Endpoint,
  adapter: adapter,
  http: [ip: {127, 0, 0, 1}, port: port],
  url: [host: "127.0.0.1", port: port, scheme: "http"],
  secret_key_base: "benchhello-secret-key-base-not-for-production-use-0123456789",
  server: System.get_env("BENCH_MODE", "plug") == "phoenix"
