# Changelog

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
