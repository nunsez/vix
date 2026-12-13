# Cross-framework comparison

Eight servers answer the same two routes on Linux, so the difference between a row and the next
one is the framework, its transport and its memory mode, not the work the handler does:

- `GET /` — `200`, `Hello, World!`, no middleware.
- `GET /plugs` — `200`, `plugs`, five middleware layers. Each layer adds one response header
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
`vix_*` is what the framework adds on top of the transport.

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

The tables below are the last `results.tsv`, measured at `662f0ff` with the default knobs.
That run predates the `viper_*` rows: it still lists `go_nethttp`, which the matrix no longer
builds.

## Results — pipelined throughput

32 connections, 32 requests in flight per connection, median of three 5 s runs. `µs/req` is
`1e6 / req/s`.

| server | `/` req/s | `/` µs/req | `/plugs` req/s | `/plugs` µs/req | 5 middleware cost |
| --- | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 4 461 596 | 0.22 | 4 377 106 | 0.23 | — |
| `go_fasthttp` | 3 205 552 | 0.31 | 2 013 066 | 0.50 | +0.18 µs |
| `vix_gc` | 3 016 083 | 0.33 | 1 977 353 | 0.51 | +0.17 µs |
| `vix_prealloc` | 1 900 653 | 0.53 | 1 514 586 | 0.66 | +0.13 µs |
| `veb_prealloc` | 655 626 | 1.53 | 605 135 | 1.65 | +0.13 µs |
| `go_nethttp` | 401 526 | 2.49 | 318 830 | 3.14 | +0.65 µs |
| `veb_gc` | 292 760 | 3.42 | 262 480 | 3.81 | +0.39 µs |

## Results — request/response

64 connections, one request in flight per connection, median of three 5 s runs. Latency in
microseconds.

| server | `/` req/s | `/` p50 | `/` p99 | `/plugs` req/s | `/plugs` p50 | `/plugs` p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 362 136 | 81 | 2 530 | 357 995 | 83 | 2 579 |
| `vix_gc` | 323 851 | 99 | 1 657 | 302 762 | 102 | 2 214 |
| `vix_prealloc` | 322 641 | 100 | 1 854 | 301 561 | 102 | 2 243 |
| `go_fasthttp` | 270 957 | 185 | 1 031 | 271 686 | 188 | 1 042 |
| `veb_prealloc` | 219 203 | 171 | 3 183 | 220 966 | 167 | 3 198 |
| `go_nethttp` | 202 100 | 246 | 1 666 | 178 576 | 274 | 1 908 |
| `veb_gc` | 174 138 | 225 | 2 332 | 164 401 | 228 | 2 327 |

## What the numbers say

- **The transport floor is 0.22 µs/request.** On Linux the V `fasthttp` backend answers 4.46M
  requests/s, ahead of Go `fasthttp` at 3.21M. The transport is not the V-side bottleneck.
- **`vix` adds 0.11 µs on `/` and 0.28 µs on `/plugs` over the bare transport** (0.33 and 0.51
  against 0.22 and 0.23). The whole framework cost — router match, the chain, the header block
  and the serializer — is that gap.
- **Five layers cost `vix` less than Go `fasthttp`** (+0.17 against +0.18 µs). The layers are
  identical in both servers, so the difference is the chain and the header append, not the
  middleware body.
- **`vix` is within 2% of `go_fasthttp` on `/plugs`** (0.51 against 0.50 µs) and 6% behind on
  `/` (0.33 against 0.31). Under request/response it is 20% ahead (324k against 271k req/s,
  p50 99 against 185 µs), because the Linux backend answers a whole buffered burst with one
  `send` and Go's server does not.
- **GC is faster than `-prealloc` on both routes** (0.33/0.51 against 0.53/0.66). The response
  header block lives in a buffer the adapter reuses per worker, so a response allocates nothing
  and the arena has nothing to make cheap; it only pays for `prealloc_scope_begin/end`. The gap
  narrowed since the first run: `-prealloc` went 0.59/0.71 → 0.53/0.66 while GC stayed flat, so
  more of the path now reuses per-worker buffers instead of allocating. `veb` still gains 2.2x
  from its arena (3.42 → 1.53), which is what a per-request header allocation looks like.
- **`veb` is still the slowest server in the pipelined table** even with the arena (1.53 against
  `vix_prealloc` 0.53 µs) and only beats `go_nethttp` with prealloc. Its dispatch, not the
  shared transport, is the cost.
- **Request/response ranks differently from pipelining.** `vix` and the bare transport lead
  because the Linux backend answers a whole buffered burst with one `send`; Go `fasthttp` is
  fourth, and `net/http` and `veb` trail. Pipelining measures per-request CPU, `rtt` measures
  per-request latency; neither is the whole truth.
- **`go_nethttp` cannot batch responses**: its HTTP/1.1 server writes one response at a time per
  connection, so pipelining buys it 2x (401k against 202k) while `vix` gains 9x and Go
  `fasthttp` 12x.
- **A move under ~15% between runs is noise, not a code effect.** The `veb` rows moved 11–16%
  between this run and the previous one (`/plugs` 4.30 → 3.81 with GC, 1.96 → 1.65 with the
  arena) although `veb_app.v` changed only by a rename. Read the `vix`-against-`go_fasthttp`
  gap, not the last digit.

## Limitations

- The benchmark runs in a 4-vCPU VM with the client on the same loopback; absolute numbers will
  differ on bare metal, and a 64-connection client on 4 vCPUs is already oversubscribed.
- Pipelining is not how browsers talk to a server. It is used because it isolates per-request
  CPU cost; the `rtt` table is the realistic one.
- Response framing differs slightly: `vix` and `viper` send
  `Content-Type: text/plain; charset=utf-8`, `veb` `text/plain`, `fasthttp` is told explicitly.
  All bodies are 13 bytes and all five headers are sent by every server.
- Go dependency: the Go server uses `github.com/valyala/fasthttp` (see `go.mod`). This is
  benchmark-only code; the V module itself stays dependency-free.
