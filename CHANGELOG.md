# Changelog

## Unreleased

* Re-emitted `MuroPlug.Step` and the HTTP/2 books with muro `0.24.10`
  (lifted byte folds, dropped in-range U64 masks, and the emitter's
  own `@compile {:inline, ...}`). `MuroInline` is kept: the
  module-wide `{:inline_size, 100}` inliner still measures faster
  (about +10–13% on HTTP/2, +3–5% on HTTP/1.1). `h2load` hello Plug
  vs the previous tree: h2c +34–39%, TLS h2 +30–33%, HTTP/1.1
  +8–10%. `BENCH.md` has the table. `bench/h2load.sh` is the harness.
* The HTTP/2 books (`MuroPlug.H2.Frame`, `MuroPlug.H2.Hpack`,
  `MuroPlug.H2.Sem`) and `MuroPlug.Step` are compiled with the Erlang
  inliner (`@compile [:inline, {:inline_size, 100}]`, plus the step's
  existing word-predicate list). The compile step is now
  `Mix.Tasks.Compile.MuroInline` (`:muro_inline`); the emitted files are
  still the `mix muro.gen` output. `h2load` hello Plug: h2c +43–47%,
  TLS h2 +46–54%, HTTP/1.1 +9–10%. `BENCH.md` has the table.
* HTTP/2 host: response header names that are already lowercase ASCII
  skip `String.downcase/1`, the session splits reply events in one pass
  and tests for an empty write without `IO.iodata_length/1`, and a frame
  header is one binary of the book's nine `encOctet` octets.

## 0.2.0 — 2026-12-03

* HTTP/2 (RFC 9113), on by default. Over TLS, ALPN offers
  `["h2", "http/1.1"]`; over TCP, a connection that starts with the
  HTTP/2 preface is h2c with prior knowledge. HTTP/1.1 is served on the
  same port otherwise. `http2: false` serves HTTP/1.1 only and keeps ALPN
  at `["http/1.1"]`. New options: `:http2` and `:http2_options`
  (`:max_concurrent_streams`, `:initial_window_size`,
  `:connection_window`, `:max_frame_size`, `:header_table_size`,
  `:max_header_block`, `:max_fields`).
* The protocol is the checked HTTP/2 books of muro-http at `1b62a3e`
  (`h2.muro`, `hpack.muro`, `h2sem.muro`), vendored under
  `priv/muro/http2/` and emitted into `MuroPlug.H2.Frame`,
  `MuroPlug.H2.Hpack` and `MuroPlug.H2.Sem`. MuroPlug.H2.Connection
  applies their transitions; MuroPlug.H2.Session, MuroPlug.H2.Worker
  and `MuroPlug.H2.Adapter` map streams to `Plug.Conn`, one process per
  stream, with streamed request bodies and flow-controlled responses.
* **Changed:** with TLS, ALPN now offers `h2` first, so an HTTP/2 client
  gets HTTP/2. Pass `http2: false` for the previous behavior. Any
  `:alpn_preferred_protocols` other than `["h2", "http/1.1"]` (or
  `["http/1.1"]`) raises `ArgumentError`.
* On HTTP/2 a Plug that raises answers `Plug.Exception.status/1`;
  WebSocket upgrades and server push are refused, and WebSockets stay on
  HTTP/1.1.
* Hex muro is `0.22.72` (`step.ex` differs only in its header).
* Tests: Mint and a raw frame client with HPAX, plus the three generated
  book test files. `mint` is a test-only dependency.
* `:http2_options` values are checked against their RFC 9113 (or host)
  ranges at startup. `WINDOW_UPDATE` increments past `2^31-1` are split
  so the 31-bit frame field cannot raise. `send_file` on 1xx/204/304
  omits `content-length`, matching `send_resp/4`.
* h2spec 2.6.0 conformance: `scripts/h2spec.sh` runs the default suite and
  `--strict` over TLS (ALPN `h2`) and h2c. Both pass on both transports
  (146 tests, 145 passed, 1 skipped by h2spec, 0 failed; strict 147 tests,
  146 passed, 1 skipped, 0 failed), repeated 25 times. It found three
  defects, now fixed, with regressions in `test/h2_conformance_test.exs`:
  * A frame on a stream the peer had reset got no answer when it arrived
    in the same read as the RST_STREAM. It is now a STREAM_CLOSED stream
    error.
  * A connection that ended after a GOAWAY the peer sent could reset the
    TCP connection when a frame was still in flight behind it. The write
    side is now shut and the socket read for a moment before it closes.
  * On a plain port, a first line that is not an HTTP/1 request line (it
    does not end in `HTTP/1.0` or `HTTP/1.1`) is an invalid HTTP/2
    preface and is answered with GOAWAY `PROTOCOL_ERROR`, not an HTTP/1.1
    400. The first read decides; with `http2: false` nothing changes.

## 0.1.1 — 2026-12-02

* Point the Hex package links, ExDoc source, and README at the
  `murolang` organization. The Hex `muro-http` link is now
  https://github.com/murolang/muro-http.

## 0.1.0

First release of `muro_plug`.

* HTTP/1.1 on Thousand Island, as a `Plug.Conn.Adapter` and as a
  Phoenix endpoint adapter (`MuroPlug.PhoenixAdapter`).
* HTTPS on `ThousandIsland.Transports.SSL`. ALPN advertises
  `http/1.1` only.
* WebSockets (RFC 6455, `WebSock`) on `ws://` and `wss://`, including
  Phoenix channels and LiveView, with optional RFC 7692
  `permessage-deflate`.
* The protocol book is the muro-http copy at `239a815` (muro-http #33).
  Header scans resume from a parked cursor. Emitted with Hex muro
  0.22.63. `lib/muro_plug/step.ex` is that emit.
* Compile time inlines the emitted word-sized predicates. The emitter
  exports every helper, so the Erlang compiler leaves them as calls
  until this step. One GET in the book fell from about 4,200 reductions
  to about 2,200. `BENCH.md` is the oha before/after.
* `CHANGELOG.md` and `BENCH.md` are part of the Hex package. The bench
  is a hello-world comparison with Bandit and Cowboy.
