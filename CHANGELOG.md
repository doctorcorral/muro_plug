# Changelog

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
  Header scans resume from a parked cursor instead of rereading the
  whole block on every chunk. Emitted with Hex muro 0.22.63.
* `CHANGELOG.md` and `BENCH.md` are part of the Hex package. The bench
  is a hello-world comparison with Bandit and Cowboy; the generated
  book is the cost, and this release does not change that path.
