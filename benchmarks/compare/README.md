# Cross-framework comparison

Eight servers answer the same two routes on Linux, so the difference between a row and the next
one is the framework, its transport and its memory mode, not the work the handler does:

- `GET /` — `200`, `Hello, World!`, no middleware.
- `GET /plugs` — `200`, `middleware`, five middleware layers. Each layer adds one response header
  (`X-Plug-1: 1` … `X-Plug-5: 1`) with a constant value and passes the request on. No logging,
  no timers, no allocation of its own: the layers are identical in cost, so they measure the
  chain, not the middleware body.

| server | transport | memory mode |
| --- | --- | --- |
| `vfast_bare` | V `fasthttp`, no router, no `vix` | default GC |
| `vix_gc` | `vix.adapter.fast` (V fasthttp) | default GC (Boehm) |
| `vix_prealloc` | `vix.adapter.fast` (V fasthttp) | `-gc none -prealloc` request arena |
| `viper_gc` | `vix.viper`, the framework's own transport | default GC (Boehm) |
| `viper_prealloc` | `vix.viper` | `-gc none -prealloc` request arena |
| `veb_gc` | veb fasthttp backend | default GC (Boehm) |
| `veb_prealloc` | veb fasthttp backend | `-gc none -prealloc` request arena |
| `go_fasthttp` | Go `fasthttp` v1.81.0 | Go GC |

`vix_*` and `viper_*` are the same application and the same five middleware layers on two
transports, so a `vix_*`-against-`viper_*` pair is the transport difference alone.

`vfast_bare` is the transport floor, not a framework row: it ignores the path and has no
middleware, so its `/plugs` row does the same work as its `/` row. The gap between it and
`vix_*` or `viper_*` is what the framework adds on top of the transport.

## Files

| path | what it is |
| --- | --- |
| `vix_app.v` | the vix server on the `fasthttp` adapter, built twice (GC and prealloc) |
| `viper_app.v` | the same server on `viper`, built twice (GC and prealloc) |
| `veb_app.v` | the veb server, built twice (GC and prealloc) |
| `vfast_bare.v` | the transport floor: a bare V `fasthttp` server |
| `go-fasthttp/main.go` | the `fasthttp` server |
| `loadgen/main.go` | the load client: raw keep-alive HTTP/1.1 over loopback |
| `run.sh` | builds everything and runs the matrix; called by the runner |
| `run-linux.sh` | the runner: starts a podman container and calls `run.sh` inside it |
| `container-setup.sh` | installs V and Go inside the container |
| `results.tsv` | the last run: `server route layers mode rps p50_us p99_us` |

## Running

```bash
cd benchmarks/compare
./run-linux.sh
```

Needs `podman` and about ten minutes. On macOS and Windows the script starts the podman
machine; on a native Linux host it runs the container directly. The container installs V 0.5.3
and Go 1.27.4, builds every server and writes `results.tsv` and `bin/` back into the checkout.

Knobs, forwarded into the container:

```bash
DURATION=10s REPS=5 WARMUP=2s ./run-linux.sh
RTT_CONNS=128 PIPE_CONNS=64 PIPE_DEPTH=64 ./run-linux.sh
SERVERS="vix_gc go_fasthttp" OUT=/tmp/head-to-head.tsv ./run-linux.sh
OUT=/tmp/run1.tsv IMAGE=fedora:42 ./run-linux.sh
```

Defaults are `DURATION=5s`, `REPS=3`, `WARMUP=1s`, `RTT_CONNS=64`, `PIPE_CONNS=32`,
`PIPE_DEPTH=32`; `SERVERS` is unset, which runs every row. Every row is measured three times
and the median is reported.

`loadgen` drives both modes with the same code. In `rtt` mode it sends one request and reads
the response before the next one, like a normal client, and reports `p50`/`p99`. In `pipe` mode
it writes 32 requests before reading the 32 responses, which takes the round trip out of the
measurement and exposes the server's per-request cost.

A single server, inside Linux:

```bash
ADDR=127.0.0.1:18101 v -prod run benchmarks/compare/vix_app.v
cd benchmarks/compare && go run ./loadgen -addr 127.0.0.1:18101 -path /plugs \
    -c 32 -depth 32 -d 5s -w 1s
```

## Environment

Linux 6.15 (Fedora 42 container in a podman VM on an Apple M1 Pro host), 4 vCPU, 8 GB, arm64.
V 0.5.3, Go 1.27.4, `fasthttp` v1.81.0. The client and the server share the VM's loopback, so
the numbers are relative to this setup, not absolute.

The tables below are the last `results.tsv`, measured at `72a2982` with the default knobs and
all eight rows.

## Results — pipelined throughput

32 connections, 32 requests in flight per connection, median of three 5 s runs. `µs/req` is
`1e6 / req/s`.

| server | `/` req/s | `/` µs/req | `/plugs` req/s | `/plugs` µs/req | 5 middleware cost |
| --- | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 4 411 046 | 0.23 | 4 391 931 | 0.23 | — |
| `viper_gc` | 3 574 111 | 0.28 | 2 375 593 | 0.42 | +0.14 µs |
| `go_fasthttp` | 3 303 789 | 0.30 | 2 034 552 | 0.49 | +0.19 µs |
| `vix_gc` | 3 045 921 | 0.33 | 1 993 745 | 0.50 | +0.17 µs |
| `viper_prealloc` | 2 041 838 | 0.49 | 1 711 919 | 0.58 | +0.09 µs |
| `vix_prealloc` | 1 866 131 | 0.54 | 1 541 819 | 0.65 | +0.11 µs |
| `veb_prealloc` | 667 351 | 1.50 | 627 614 | 1.59 | +0.09 µs |
| `veb_gc` | 293 927 | 3.40 | 263 891 | 3.79 | +0.39 µs |

## Results — request/response

64 connections, one request in flight per connection, median of three 5 s runs. Latency in
microseconds.

| server | `/` req/s | `/` p50 | `/` p99 | `/plugs` req/s | `/plugs` p50 | `/plugs` p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 357 559 | 87 | 2 577 | 355 779 | 82 | 2 599 |
| `viper_gc` | 353 659 | 83 | 2 309 | 331 625 | 90 | 2 048 |
| `viper_prealloc` | 339 100 | 92 | 1 823 | 319 544 | 99 | 1 998 |
| `vix_gc` | 321 206 | 100 | 1 739 | 300 410 | 97 | 2 311 |
| `vix_prealloc` | 316 741 | 96 | 1 810 | 299 833 | 95 | 2 528 |
| `go_fasthttp` | 284 650 | 180 | 879 | 271 999 | 186 | 1 003 |
| `veb_prealloc` | 228 140 | 198 | 1 734 | 233 885 | 203 | 1 487 |
| `veb_gc` | 178 078 | 226 | 1 992 | 167 029 | 237 | 2 009 |

## What the numbers say

- **The transport floor is 0.23 µs/request.** On Linux the V `fasthttp` backend answers 4.41M
  requests/s on both routes; `vfast_bare` ignores the path, so its two rows are the same
  measurement. The transport is not the V-side bottleneck.
- **`viper_gc` is the fastest framework row.** 0.28 µs on `/` and 0.42 µs on `/plugs` — 0.05
  and 0.19 µs over the bare transport, against 0.10 and 0.27 µs for `vix_gc`. It is ahead of Go
  `fasthttp` on both routes (3.57M against 3.30M req/s, 2.38M against 2.03M).
- **The transport is worth 17–19% to the same application.** `viper_gc` and `vix_gc` run the
  same handler, router and middleware; the own transport answers 3.57M against 3.05M req/s on
  `/` and 2.38M against 1.99M on `/plugs`. Under request/response the gap is 10% (354k against
  321k).
- **Five layers cost `viper` less than `vix`** (+0.14 against +0.17 µs) and both less than Go
  `fasthttp` (+0.19). The layers are identical in every server, so the difference is the chain
  and the header append, not the middleware body.
- **GC beats `-prealloc` on both transports** (0.28/0.42 against 0.49/0.58 for `viper`,
  0.33/0.50 against 0.54/0.65 for `vix`). The response header block lives in a buffer the
  transport reuses per worker, so a response allocates nothing and the arena has nothing to
  make cheap; it only pays for `prealloc_scope_begin/end`. Under request/response the arena
  costs 1–4% (321k → 317k, 354k → 339k): most of its cost hides behind the round trip and
  surfaces only when pipelining measures per-request CPU.
- **`veb` needs its arena and is still last.** It gains 2.3x from prealloc (3.40 → 1.50 µs) —
  what a per-request header allocation looks like — and remains 2.8x behind `vix_prealloc`
  (1.50 against 0.54 µs). Its dispatch, not the shared transport, is the cost: pipelining buys
  it only 1.7x (178k → 294k) where the `fasthttp` backends gain 9–12x.
- **Request/response ranks differently from pipelining.** `viper_gc` sits at the transport
  floor (354k against 358k req/s, p50 83 against 87 µs); `vix` follows at 321k, Go `fasthttp`
  at 285k, and `veb` trails. Pipelining measures per-request CPU, `rtt` measures per-request
  latency; neither is the whole truth.
- **Go `fasthttp` has the tightest tail.** p99 is 879/1003 µs against 1.5–2.6 ms for the V
  rows. The median does not predict it: on `/` `viper_gc` answers in 83 µs, the lowest of any
  row, and still has a p99 of 2.3 ms, 1.4 ms above Go `fasthttp`.
- **Pipelined throughput repeats within ~4%**; the tail does not. Against the previous run at
  `662f0ff` every `pipe` row moved 0.4–3.7% (`vix_gc` +1%, `go_fasthttp` +3%), while
  `veb_prealloc` p99 on `/plugs` went 3 198 → 1 487 µs. Read the `viper`-against-`vix` gap and
  the `vix`-against-`go_fasthttp` gap, not the last digit.

## Limitations

- The benchmark runs in a 4-vCPU VM with the client on the same loopback; absolute numbers will
  differ on bare metal, and a 64-connection client on 4 vCPUs is already oversubscribed.
- Pipelining is not how browsers talk to a server. It is used because it isolates per-request
  CPU cost; the `rtt` table is the realistic one.
- Response framing differs slightly: `vix` and `viper` send
  `Content-Type: text/plain; charset=utf-8`, `veb` `text/plain`, `fasthttp` is told explicitly.
  The `/` body is 13 bytes everywhere; on `/plugs` `vix` and `viper` send `middleware`
  (10 bytes), Go `fasthttp` sends `plugs` (5 bytes) and `vfast_bare` keeps its 13-byte body.
  All five headers are sent by every server.
- Go dependency: the Go server uses `github.com/valyala/fasthttp` (see `go.mod`). This is
  benchmark-only code; the V module itself stays dependency-free.
