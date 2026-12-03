#!/bin/sh
# Run h2spec (https://github.com/summerwind/h2spec) against a MuroPlug
# server: the default suite, then --strict, each over TLS with ALPN "h2"
# and over plaintext h2c with prior knowledge. The server is
# scripts/h2spec_server.exs on ephemeral 127.0.0.1 ports with a fresh
# throwaway certificate.
#
# usage: scripts/h2spec.sh
# H2SPEC names the h2spec binary (default: h2spec on PATH).
# H2SPEC_TIMEOUT is the per-case timeout in seconds (default 2).
# MIX_ENV is the Mix environment the server runs in (default: dev).
set -eu

H2SPEC=${H2SPEC:-h2spec}
H2SPEC_TIMEOUT=${H2SPEC_TIMEOUT:-2}
root=$(cd "$(dirname "$0")/.." && pwd)

if ! command -v "$H2SPEC" >/dev/null 2>&1; then
  echo "h2spec: $H2SPEC not found; install h2spec 2.6.0 or set H2SPEC" >&2
  exit 1
fi

dir=$(mktemp -d)
pid=
cleanup() {
  if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -nodes -days 1 -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 \
  -keyout "$dir/server.key" -out "$dir/server.pem" >"$dir/openssl.out" 2>&1; then
  echo "h2spec: openssl failed to make a test certificate" >&2
  cat "$dir/openssl.out" >&2
  exit 1
fi

cd "$root"
MIX_ENV=${MIX_ENV:-dev} mix compile >"$dir/compile.out" 2>&1 || {
  cat "$dir/compile.out" >&2
  exit 1
}
MIX_ENV=${MIX_ENV:-dev} mix run --no-halt scripts/h2spec_server.exs \
  "$dir/server.pem" "$dir/server.key" >"$dir/srv.out" 2>"$dir/srv.err" &
pid=$!

tls_port=
h2c_port=
i=0
while [ "$i" -lt 600 ]; do
  tls_port=$(sed -n 's/^listening tls \([0-9][0-9]*\)$/\1/p' "$dir/srv.out")
  h2c_port=$(sed -n 's/^listening h2c \([0-9][0-9]*\)$/\1/p' "$dir/srv.out")
  [ -n "$tls_port" ] && [ -n "$h2c_port" ] && break
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep 0.1
  i=$((i + 1))
done
if [ -z "$tls_port" ] || [ -z "$h2c_port" ]; then
  echo "h2spec: the server did not print its listening ports" >&2
  cat "$dir/srv.err" >&2
  exit 1
fi

status=0
for transport in tls h2c; do
  if [ "$transport" = tls ]; then
    port=$tls_port
    flags="--tls --insecure"
  else
    port=$h2c_port
    flags=
  fi
  for mode in "" "--strict"; do
    label="$transport${mode:+ $mode}"
    # shellcheck disable=SC2086
    if "$H2SPEC" $flags $mode -h 127.0.0.1 -p "$port" \
         -o "$H2SPEC_TIMEOUT" >"$dir/out.txt" 2>&1 \
       && grep -q ' 0 failed$' "$dir/out.txt"; then
      echo "h2spec $label: $(grep ' tests, ' "$dir/out.txt" | tail -n 1)"
    else
      cat "$dir/out.txt"
      echo "h2spec $label: FAILED" >&2
      status=1
    fi
  done
done
exit "$status"
