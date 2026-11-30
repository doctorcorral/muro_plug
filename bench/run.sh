#!/usr/bin/env bash
# Keep-alive HTTP/1.1 hello-world: muro_plug vs Bandit vs Cowboy.
#
# The same BenchHello.Plug answers every request. BENCH_MODE=phoenix
# mounts that Plug on one Phoenix endpoint and swaps only the adapter.
#
# oha 1.17.0, HTTP/1.1, keep-alive (the default: --disable-keepalive is
# not set). Servers are pinned with taskset to logical CPUs 0-3 and oha
# to 4-7. The governor is printed and left alone.
#
#   bench/run.sh              # plug ladder, drip, then the phoenix ladder
#   bench/run.sh plug         # plug ladder and the drip
#   bench/run.sh phoenix      # phoenix ladder
#   bench/run.sh drip         # in-VM partial-request reductions
#   BENCH_Z=15s bench/run.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

OHA="${OHA:-oha}"
PORT="${BENCH_PORT:-4017}"
Z="${BENCH_Z:-15s}"
WARM="${BENCH_WARM:-3s}"
SERVER_CPUS="${BENCH_SERVER_CPUS:-0-3}"
OHA_CPUS="${BENCH_OHA_CPUS:-4-7}"
OUT="${BENCH_OUT:-/tmp/plug1-bench}"
MODES="${1:-both}"

export MIX_ENV=prod

mkdir -p "$OUT"

echo "governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
echo "server_cpus=$SERVER_CPUS oha_cpus=$OHA_CPUS port=$PORT z=$Z warm=$WARM"
echo "oha=$("$OHA" --version)"
echo "elixir=$(elixir --version | tr '\n' ' ')"
free -g | awk 'NR==2 {print "mem_available_gb="$7}'

if ss -ltn | awk '{print $4}' | grep -Eq ":${PORT}$"; then
  echo "port $PORT is already in use" >&2
  exit 1
fi

echo "compiling prod bench app"
mix deps.get
mix compile

SERVER_PID=""

stop_server() {
  if [[ -n "${SERVER_PID}" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$SERVER_PID" 2>/dev/null; then
      kill -9 "$SERVER_PID" 2>/dev/null || true
    fi
  fi
  SERVER_PID=""
  # Wait until the port is free so the next server can bind it.
  for _ in $(seq 1 50); do
    if ! ss -ltn | awk '{print $4}' | grep -Eq ":${PORT}$"; then
      return 0
    fi
    sleep 0.1
  done
}

trap stop_server EXIT

start_server() {
  local server="$1" mode="$2"
  stop_server
  BENCH_SERVER="$server" BENCH_MODE="$mode" BENCH_PORT="$PORT" \
    taskset -c "$SERVER_CPUS" \
    mix run --no-halt >"$OUT/server-${mode}-${server}.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 80); do
    if ss -ltn | awk '{print $4}' | grep -Eq ":${PORT}$"; then
      if command -v taskset >/dev/null; then
        taskset -cp "$SERVER_PID" >"$OUT/affinity-${mode}-${server}.txt" 2>&1 || true
      fi
      return 0
    fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "server exited early ($server $mode)" >&2
      tail -60 "$OUT/server-${mode}-${server}.log" >&2 || true
      return 1
    fi
    sleep 0.1
  done
  echo "server did not listen on $PORT ($server $mode)" >&2
  tail -60 "$OUT/server-${mode}-${server}.log" >&2 || true
  return 1
}

run_oha() {
  local tag="$1" conc="$2"
  shift 2
  local dest="$OUT/${tag}.json"
  taskset -c "$OHA_CPUS" "$OHA" --no-tui --http-version 1.1 \
    -c "$conc" -z "$WARM" --output-format quiet \
    "$@" "http://127.0.0.1:${PORT}/" >/dev/null
  taskset -c "$OHA_CPUS" "$OHA" --no-tui --http-version 1.1 \
    -c "$conc" -z "$Z" --output-format json \
    "$@" -o "$dest" "http://127.0.0.1:${PORT}/"
  python3 - "$dest" "$tag" <<'PY'
import json, sys
path, tag = sys.argv[1], sys.argv[2]
d = json.load(open(path))
summary = d.get("summary", d)
status = d.get("statusCodeDistribution") or d.get("status_code_distribution") or {}
pct = d.get("latencyPercentiles") or {}
rps = summary.get("requestsPerSec") if isinstance(summary, dict) else None
avg = summary.get("average") if isinstance(summary, dict) else None
print(
    f"RESULT {tag} rps={rps} avg_s={avg} p50_s={pct.get('p50')} "
    f"p99_s={pct.get('p99')} status={status}"
)
PY
}

header_flags() {
  local i
  for i in $(seq -w 1 30); do
    printf -- '-H\0x-extra-%s: %s\0' "$i" "hhhhhhhhhhhhhhhhhhhhhhhhhhhhhhhh"
  done
}

run_ladder() {
  local mode="$1"
  local server c
  for c in 16 32 64 128; do
    for server in muro bandit cowboy; do
      echo "=== oha $mode $server c=$c z=$Z load=$(cut -d' ' -f1-3 /proc/loadavg) ==="
      start_server "$server" "$mode"
      run_oha "${mode}-${server}-c${c}" "$c"
      stop_server
    done
  done
  for server in muro bandit cowboy; do
    echo "=== oha $mode $server many-headers c=64 load=$(cut -d' ' -f1-3 /proc/loadavg) ==="
    start_server "$server" "$mode"
    mapfile -d '' hargs < <(header_flags)
    run_oha "${mode}-${server}-headers-c64" 64 "${hargs[@]}"
    stop_server
  done
}

run_drip() {
  local server
  for server in muro bandit cowboy; do
    echo "=== drip $server (in-vm, cores $SERVER_CPUS) ==="
    BENCH_SERVER="$server" BENCH_MODE=plug BENCH_PORT="$PORT" \
      taskset -c "$SERVER_CPUS" \
      mix run --no-start -e '
        {:ok, _} = Application.ensure_all_started(:bench_hello)
        r = BenchHello.Drip.measure()
        top = r.top |> Enum.take(3) |> inspect(limit: 8)
        IO.puts(
          "DRIP headers=#{r.headers} bytes=#{r.bytes} n=#{r.n} " <>
            "full_red=#{r.full_reductions} red_med=#{r.reductions_median} " <>
            "red_min=#{r.reductions_min} red_max=#{r.reductions_max} " <>
            "wall_us_med=#{r.wall_us_median} top=#{top}"
        )
      ' | tee "$OUT/drip-${server}.txt"
  done
}

case "$MODES" in
  plug)
    run_ladder plug
    run_drip
    ;;
  phoenix)
    run_ladder phoenix
    ;;
  drip) run_drip ;;
  both)
    run_ladder plug
    run_drip
    # Phoenix at the same points as the Plug ladder.
    run_ladder phoenix
    ;;
  *)
    echo "usage: $0 [plug|phoenix|drip|both]" >&2
    exit 2
    ;;
esac

echo "BENCH_DONE out=$OUT"
