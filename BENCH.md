# Benchmark

2026-11-30 sitting of `bench/run.sh` on this tree. muro_plug, Bandit,
and Cowboy serve the same `BenchHello.Plug` (HTTP/1.1, `200` with body
`hello`, `text/plain`). Phoenix mode mounts that Plug on
`BenchHello.Endpoint` and swaps only the adapter
(`MuroPlug.PhoenixAdapter`, `Bandit.PhoenixAdapter`,
`Phoenix.Endpoint.Cowboy2Adapter`).

No request-path patch was applied after these measurements. Regenerating
the book with Hex muro 0.22.63 did not change the emitted step body
(sha256 `30fccbe9885cf662357fecda7a915474f2fd74e22eb4ef6e068fba3aba4cbc1d`).
The gap below is the generated book.

## Machine

| | |
| --- | --- |
| Host | omarzo |
| CPU | Intel Core i7-7820HQ @ 2.90 GHz, 1 socket, 4 cores, 8 threads |
| SMT siblings | 0/4, 1/5, 2/6, 3/7 |
| RAM | 16,214,764 kB (~15.5 GiB) |
| Governor | `powersave` (`/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor`). Not changed. |
| Elixir / OTP | 1.20.4 / OTP 29 (erts 17.1) |
| Load generator | oha 1.17.0 (`/home/rcc/.local/bin/oha`) |

`taskset -c 0-3` pins the server. `taskset -c 4-7` pins oha. Those are
not two physical cores each: each server thread shares a physical core
with an oha thread (sibling pairs above). Both sides get one SMT thread
of every physical core. The same split was used for an earlier sitting.
The BEAM is started without `+S`.

The box was shared with other work. Each row records 1-minute loadavg
at the start of that case. Absolute req/s move with that load. Compare
servers inside one mode. Do not average the Plug sitting with the
Phoenix sitting: the Plug ladder started near load 9–13, and the
Phoenix ladder started near 1.6 and climbed toward 7.

## Packages

From `bench/mix.lock`, except muro_plug, which is a path dependency
on this tree (`0.1.0`).

| Package | Version |
| --- | --- |
| muro_plug | 0.1.0 |
| muro | 0.22.63 |
| bandit | 1.15.0 |
| plug_cowboy | 2.9.0 |
| cowboy | 2.21.0 |
| cowlib | 2.22.0 |
| ranch | 2.4.0 |
| phoenix | 1.8.17 |
| thousand_island | 1.6.0 |
| plug | 1.20.4 |
| hpax | 1.1.0 |

Bandit 1.15.0 HTTP/1 defaults: `max_header_count` 50,
`max_header_length` 10_000. Cowboy defaults: 100 headers, header value
4,096 bytes. The dripped request stays under both.

## How to run

From `bench/`, with `openssl` unnecessary here and no `MIX_BUILD_PATH`:

```sh
bash ./run.sh plug      # Plug ladder, then the drip
bash ./run.sh phoenix   # Phoenix ladder
bash ./run.sh drip      # drip only
```

`MIX_ENV=prod`. The script refuses to start when the port is taken.
Default port is 4017 (`BENCH_PORT`). Duration is 15s (`BENCH_Z`) after
a 3s warmup (`BENCH_WARM`).

Server:

```sh
MIX_ENV=prod BENCH_SERVER=muro BENCH_MODE=plug BENCH_PORT=4017 \
  taskset -c 0-3 mix run --no-halt
```

`BENCH_SERVER` is `muro`, `bandit`, or `cowboy`. `BENCH_MODE` is
`plug` or `phoenix`.

oha (HTTP/1.1, keep-alive left on; `--disable-keepalive` is not
passed). Warmup, then the measured run:

```sh
taskset -c 4-7 oha --no-tui --http-version 1.1 \
  -c 64 -z 3s --output-format quiet \
  http://127.0.0.1:4017/

taskset -c 4-7 oha --no-tui --http-version 1.1 \
  -c 64 -z 15s --output-format json \
  -o /tmp/plug1-bench/plug-muro-c64.json \
  http://127.0.0.1:4017/
```

The ladder is concurrencies 16, 32, 64, 128. At each concurrency the
script runs muro, then Bandit, then Cowboy. The many-headers case is
the same GET at `-c 64` plus 30 headers, `x-extra-01` through
`x-extra-30`, each value 32 `h` characters.

Every measured response in the tables was status 200 only.

## Plug mode

Started 2026-11-30T13:04:08-06:00. req/s is oha `summary.requestsPerSec`.
Latency is `summary.average`, `latencyPercentiles.p50`, and `p99`,
converted from seconds. `load` is the first field of `/proc/loadavg`.

| c | server | req/s | avg µs | p50 µs | p99 µs | load | responses |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 16 | muro_plug | 7,405.51 | 2,156 | 1,950 | 6,901 | 9.52 | 111,093 |
| 16 | Bandit | 13,617.35 | 1,171 | 640 | 5,176 | 10.91 | 204,305 |
| 16 | Cowboy | 11,268.36 | 1,415 | 1,114 | 5,183 | 12.83 | 169,080 |
| 32 | muro_plug | 16,646.78 | 1,918 | 1,818 | 4,850 | 12.58 | 249,719 |
| 32 | Bandit | 36,107.95 | 882 | 823 | 2,273 | 12.24 | 541,930 |
| 32 | Cowboy | 24,635.90 | 1,295 | 1,137 | 4,110 | 11.56 | 369,638 |
| 64 | muro_plug | 19,788.11 | 3,230 | 3,082 | 7,544 | 11.00 | 296,840 |
| 64 | Bandit | 42,324.44 | 1,508 | 1,416 | 3,032 | 9.57 | 635,000 |
| 64 | Cowboy | 22,902.99 | 2,791 | 2,377 | 9,911 | 8.28 | 343,545 |
| 128 | muro_plug | 21,103.07 | 6,062 | 5,685 | 12,763 | 8.80 | 316,502 |
| 128 | Bandit | 41,897.26 | 3,051 | 2,888 | 6,391 | 7.83 | 628,494 |
| 128 | Cowboy | 32,299.49 | 3,959 | 3,594 | 9,974 | 9.28 | 484,474 |

Many headers, c=64:

| server | req/s | avg µs | p50 µs | p99 µs | load | responses |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| muro_plug | 7,542.64 | 8,481 | 7,765 | 19,908 | 8.07 | 113,101 |
| Bandit | 25,141.44 | 2,541 | 2,354 | 5,397 | 7.41 | 377,125 |
| Cowboy | 15,476.27 | 4,130 | 3,790 | 11,124 | 6.81 | 232,118 |

At c=64 Bandit is 2.14× muro_plug and Cowboy is 1.16×. Thirty extra
headers widen that to 3.33× and 2.05×.

## Phoenix mode

Started 2026-11-30T13:11:16-06:00, finished 13:16:21.

| c | server | req/s | avg µs | p50 µs | p99 µs | load | responses |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 16 | muro_plug | 23,358.84 | 682 | 655 | 1,185 | 1.64 | 350,424 |
| 16 | Bandit | 44,111.59 | 360 | 356 | 589 | 2.43 | 661,799 |
| 16 | Cowboy | 32,510.18 | 489 | 449 | 1,197 | 3.24 | 487,741 |
| 32 | muro_plug | 21,505.97 | 1,485 | 1,419 | 3,154 | 4.26 | 322,588 |
| 32 | Bandit | 41,788.93 | 762 | 750 | 1,707 | 5.59 | 626,890 |
| 32 | Cowboy | 30,487.60 | 1,046 | 950 | 2,964 | 5.83 | 457,317 |
| 64 | muro_plug | 19,006.14 | 3,364 | 3,182 | 7,746 | 5.81 | 285,084 |
| 64 | Bandit | 37,891.59 | 1,685 | 1,519 | 4,323 | 5.86 | 568,492 |
| 64 | Cowboy | 29,043.18 | 2,199 | 2,021 | 5,548 | 6.64 | 435,796 |
| 128 | muro_plug | 20,846.29 | 6,136 | 5,827 | 13,031 | 7.09 | 312,629 |
| 128 | Bandit | 41,383.11 | 3,089 | 2,869 | 7,275 | 7.76 | 620,769 |
| 128 | Cowboy | 30,518.74 | 4,190 | 3,696 | 11,129 | 7.36 | 457,762 |

Many headers, c=64:

| server | req/s | avg µs | p50 µs | p99 µs | load | responses |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| muro_plug | 7,711.66 | 8,295 | 7,642 | 18,357 | 7.25 | 115,633 |
| Bandit | 23,020.34 | 2,774 | 2,574 | 7,015 | 6.48 | 345,374 |
| Cowboy | 15,123.85 | 4,226 | 3,938 | 10,186 | 6.47 | 226,839 |

At c=64 Bandit is 1.99× muro_plug and Cowboy is 1.53×. Thirty extra
headers widen that to 2.99× and 1.96×.

Phoenix does not beat Plug for muro_plug once load is taken into
account. Plug c=64 was 19,788 req/s at load 11.00. Phoenix c=64 was
19,006 req/s at load 5.81. The quiet c=16 Phoenix row (23,359 req/s at
load 1.64) against the busy Plug c=16 row (7,406 req/s at load 9.52)
is the load difference, not an adapter win.

## Dripped request

`BenchHello.Drip` runs in the server VM (`taskset -c 0-3`,
`BENCH_MODE=plug`). It is not an oha run. oha's CPU split does not
apply: the client and the server share cores 0–3.

The request is 6,692 bytes. `header_count` is 42 nonempty lines: the
request line plus 41 header lines. Values are at most 160 bytes, so
the count stays under Bandit's default of 50 headers and Cowboy's
default of 100. A one-shot send of the same bytes is `full_red`. The
drip sends 64-byte chunks with a 1 ms pause after each chunk (~105
pauses). Eleven drips are taken, the first is dropped, and the median
of the other ten is reported.

Reductions are the sum of `Process.info(pid, :reductions)` deltas for
every process except the client, taken after the response is fully
read and before `:gen_tcp.close/1`. Closing first lets the keep-alive
handler exit and drops its reductions.

| server | one-shot reductions | drip median | drip min | drip max | wall µs median |
| --- | ---: | ---: | ---: | ---: | ---: |
| muro_plug | 30,102 | 402,862 | 402,847 | 408,912 | 212,116 |
| Bandit | 9,601 | 18,429 | 18,119 | 24,185 | 212,010 |
| Cowboy | 15,160 | 32,808 | 32,765 | 34,426 | 211,949 |

Wall time is ~212 ms on all three. That is the client's pause schedule,
not server time, so it does not rank the servers.

The hottest process on the largest muro_plug sample had 402,391 of
the 402,862 reductions (`proc_lib.init_p/5` initial call, a
`gen_server`). Bandit's hottest had 17,663 of 18,429, the same shape.
Cowboy's hottest had 32,408 of 32,808 and its initial call was
`cowboy_http`. The connection process is the cost.

A full buffer already costs muro_plug 3.1× Bandit's reductions
(30,102 / 9,601). Dripping the same bytes costs 21.9× (402,862 /
18,429). muro_plug's drip is 13.4× its own one-shot. Bandit's drip is
1.9× its one-shot. Cowboy's is 2.2×. Resuming the header scan parks a
cursor, and the book still re-walks the partial block on each chunk.
A partial header is not cheap.

## Why the oha gap stayed

A separate single-process probe on this host (powersave, loop overhead
subtracted) put one keep-alive GET at about 4,228 net reductions and
199 µs inside `MuroPlug.Step.step`. `Book.hand` was about 679,
`HTTP.headers` about 173, and `Book.views` about 119.

eprof of 1,500 keep-alive GETs spread the time across generated
helpers: `erts_internal:port_command` 12.95% of time, `binary:match/2`
106,500 calls and 5.98%, `u64eq` 279,000 calls and 5.59%, plus
`muro__not` / `muro__or` / `muro__and`, `u8eq`, and `binary:part`.
`binary:compile_pattern/1` ran about twice per request (3,000 calls /
1,500 requests) inside the generated module. muro 0.22.63 has no Elixir
emit flag that hoists that pattern. Editing `lib/muro_plug/step.ex` by
hand is not allowed (`mix muro.gen --check` owns it).

Nothing left on the host path is large enough to close a 2.0–2.1×
keep-alive gap, or the larger header and drip gaps. This release does
not claim a speedup over the merged tree.
