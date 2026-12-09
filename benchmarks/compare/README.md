# Cross-framework comparison

Seven servers answer the same two routes on Linux, so the difference between a row and the next
one is the framework and its memory mode, not the work the handler does:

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
| `veb_gc` | veb fasthttp backend | default GC (Boehm) |
| `veb_prealloc` | veb fasthttp backend | `-gc none -prealloc` request arena |
| `go_nethttp` | Go `net/http` | Go GC |
| `go_fasthttp` | Go `fasthttp` v1.81.0 | Go GC |

`vfast_bare` is the transport floor, not a framework row: it ignores the path and has no
middleware, so its `/plugs` row does the same work as its `/` row. The gap between it and
`vix_*` is what the framework adds on top of the transport.

## Files

| path | what it is |
| --- | --- |
| `vix_app.v` | the vix server, built twice (GC and prealloc) |
| `veb_app.v` | the veb server, built twice (GC and prealloc) |
| `vfast_bare.v` | the transport floor: a bare V `fasthttp` server |
| `go-nethttp/main.go` | the `net/http` server |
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

## Results — pipelined throughput

32 connections, 32 requests in flight per connection, median of three 5 s runs. `µs/req` is
`1e6 / req/s`.

| server | `/` req/s | `/` µs/req | `/plugs` req/s | `/plugs` µs/req | 5 middleware cost |
| --- | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 4 434 734 | 0.23 | 4 397 216 | 0.23 | — |
| `go_fasthttp` | 3 192 879 | 0.31 | 2 022 156 | 0.49 | +0.18 µs |
| `vix_gc` | 2 942 138 | 0.34 | 1 969 541 | 0.51 | +0.17 µs |
| `vix_prealloc` | 1 697 478 | 0.59 | 1 413 788 | 0.71 | +0.12 µs |
| `veb_prealloc` | 635 584 | 1.57 | 510 964 | 1.96 | +0.38 µs |
| `go_nethttp` | 405 022 | 2.47 | 316 322 | 3.16 | +0.69 µs |
| `veb_gc` | 292 075 | 3.42 | 232 627 | 4.30 | +0.88 µs |

## Results — request/response

64 connections, one request in flight per connection, median of three 5 s runs. Latency in
microseconds.

| server | `/` req/s | `/` p50 | `/` p99 | `/plugs` req/s | `/plugs` p50 | `/plugs` p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 350 070 | 82 | 2 426 | 356 615 | 82 | 2 568 |
| `vix_gc` | 327 255 | 91 | 1 887 | 311 055 | 98 | 2 141 |
| `vix_prealloc` | 317 484 | 96 | 1 995 | 307 820 | 102 | 1 980 |
| `go_fasthttp` | 279 905 | 180 | 944 | 270 605 | 187 | 1 021 |
| `veb_prealloc` | 221 517 | 167 | 3 196 | 214 735 | 163 | 3 288 |
| `go_nethttp` | 203 566 | 240 | 1 713 | 175 204 | 280 | 1 939 |
| `veb_gc` | 171 837 | 224 | 2 317 | 145 579 | 275 | 2 357 |

## What the numbers say

- **The transport floor is 0.23 µs/request.** On Linux the V `fasthttp` backend answers 4.4M
  requests/s, ahead of Go `fasthttp` at 3.2M. The transport is not the V-side bottleneck.
- **`vix` adds 0.11 µs on `/` and 0.28 µs on `/plugs` over the bare transport.** The whole
  framework cost — router match, the chain, the header block and the serializer — is that gap.
- **Five layers cost `vix` less than Go `fasthttp`** (+0.17 against +0.18 µs). The layers are
  identical in both servers, so the difference is the chain and the header append, not the
  middleware body.
- **`vix` is within 3% of `go_fasthttp` on `/plugs`** (0.51 against 0.49 µs) and 9% behind on
  `/` (0.34 against 0.31). Under request/response it is 17% ahead (327k against 280k req/s,
  p50 91 against 180 µs), because the Linux backend answers a whole buffered burst with one
  `send` and Go's server does not.
- **GC is now faster than `-prealloc` on both routes** (0.34/0.51 against 0.59/0.71). The
  response header block lives in a buffer the adapter reuses per worker, so a response
  allocates nothing and the arena has nothing to make cheap; it only pays for
  `prealloc_scope_begin/end`. `veb` still gains 2.2x from its arena (3.42 → 1.57), which is
  what a per-request header allocation looks like.
- **`veb` is the slowest server in the pipelined table** even with the arena (1.57 against
  `vix_prealloc` 0.59 µs) and only beats `go_nethttp` with prealloc. Its dispatch, not the
  shared transport, is the cost.
- **Request/response ranks differently from pipelining.** `vix` and the bare transport lead
  because the Linux backend answers a whole buffered burst with one `send`; Go `fasthttp` is
  fourth, and `net/http` and `veb` trail. Pipelining measures per-request CPU, `rtt` measures
  per-request latency; neither is the whole truth.
- **`go_nethttp` cannot batch responses**: its HTTP/1.1 server writes one response at a time per
  connection, which is why its pipelined row is close to its `rtt` row while every other server
  gains an order of magnitude.

## Limitations

- The benchmark runs in a 4-vCPU VM with the client on the same loopback; absolute numbers will
  differ on bare metal, and a 64-connection client on 4 vCPUs is already oversubscribed.
- Pipelining is not how browsers talk to a server. It is used because it isolates per-request
  CPU cost; the `rtt` table is the realistic one.
- Response framing differs slightly: `vix` sends `Content-Type: text/plain; charset=utf-8`,
  `veb` `text/plain`, `net/http` detects the type, `fasthttp` is told explicitly. All bodies are
  13 bytes and all five headers are sent by every server.
- Go dependency: the two Go servers use `github.com/valyala/fasthttp` (see `go.mod`). This is
  benchmark-only code; the V module itself stays dependency-free.
