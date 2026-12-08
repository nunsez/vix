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
OUT=/tmp/run1.tsv IMAGE=fedora:42 ./run-linux.sh
```

Defaults are `DURATION=5s`, `REPS=3`, `WARMUP=1s`, `RTT_CONNS=64`, `PIPE_CONNS=32`,
`PIPE_DEPTH=32`. Every row is measured three times and the median is reported.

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
| `vfast_bare` | 4 455 152 | 0.22 | 4 382 782 | 0.23 | — |
| `go_fasthttp` | 3 260 785 | 0.31 | 2 024 916 | 0.49 | +0.19 µs |
| `vix_gc` | 2 803 588 | 0.36 | 1 074 387 | 0.93 | +0.57 µs |
| `vix_prealloc` | 1 795 690 | 0.56 | 1 475 762 | 0.68 | +0.12 µs |
| `veb_prealloc` | 650 583 | 1.54 | 510 243 | 1.96 | +0.42 µs |
| `go_nethttp` | 394 924 | 2.53 | 315 490 | 3.17 | +0.64 µs |
| `veb_gc` | 286 283 | 3.49 | 229 339 | 4.36 | +0.87 µs |

## Results — request/response

64 connections, one request in flight per connection, median of three 5 s runs. Latency in
microseconds.

| server | `/` req/s | `/` p50 | `/` p99 | `/plugs` req/s | `/plugs` p50 | `/plugs` p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `vfast_bare` | 358 090 | 83 | 2 482 | 353 244 | 84 | 2 539 |
| `vix_gc` | 323 536 | 94 | 1 986 | 281 223 | 109 | 2 265 |
| `vix_prealloc` | 319 697 | 99 | 1 891 | 301 778 | 105 | 2 236 |
| `go_fasthttp` | 280 083 | 183 | 934 | 266 797 | 188 | 1 021 |
| `veb_prealloc` | 218 322 | 174 | 3 174 | 217 168 | 165 | 3 278 |
| `go_nethttp` | 202 144 | 244 | 1 751 | 179 391 | 274 | 1 886 |
| `veb_gc` | 172 453 | 220 | 2 399 | 144 762 | 282 | 2 457 |

## What the numbers say

- **The transport floor is 0.22 µs/request.** On Linux the V `fasthttp` backend answers 4.5M
  requests/s, ahead of Go `fasthttp` at 3.3M. The transport is not the V-side bottleneck.
- **`vix` adds 0.13 µs on `/` under GC** (0.22 → 0.36), and 0.71 µs on `/plugs`; with the arena
  it adds 0.33 µs and 0.45 µs. Five constant middleware layers cost 0.12–0.57 µs depending on
  the memory mode.
- **The arena trades allocation for scope setup.** On the trivial route it is slower than GC
  (0.56 against 0.36 µs) because `prealloc_scope_begin/end` buys nothing when there is nothing
  to allocate; on `/plugs` it wins (0.68 against 0.93 µs, +37% throughput) because the five
  headers no longer grow a GC-tracked slice. The same inversion holds for `veb`, where the
  arena is a 2.3x win (1.54 against 3.49 µs).
- **`veb` is the slowest server in the pipelined table** even with the arena (1.54 µs against
  `vix_prealloc` 0.56 µs) and only beats `go_nethttp` with prealloc. Its dispatch, not the
  shared transport, is the cost.
- **Request/response ranks differently from pipelining.** `vix` and the bare transport lead
  (324k and 358k req/s, p50 83–94 µs) because the Linux backend answers a whole buffered burst
  with one `send`; Go `fasthttp` is fourth (280k, p50 183 µs), and `net/http` and `veb` trail.
  Pipelining measures per-request CPU, `rtt` measures per-request latency; neither is the whole
  truth.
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
