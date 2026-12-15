# vix — Roadmap

The plan and the record of what is done. `v0.1.0` is released: phases 0–12, 14–18, 20 and 21
are finished. What remains is the own transport (13), which replaces `fasthttp`; phase 19 is out
of v0.1 and becomes a library over `vix.pool`.

Decisions are `D*`, measured facts `E*`; both live in `SPECIFICATION.md`. A finished task is
one line here — the argument behind it is the decision it cites, not a paragraph.

## Progress

**128 tasks** — 119 done, 5 open, 2 deferred, 2 removed.

Ticking a box is the only status tracking this project has: update it in the same commit that
completes the work. `[x]` done, `[~]` deferred with no date, `[-]` removed or superseded (kept
for history), `[ ]` open. A box ticked without a green gate is a lie.

The gate is `v make.vsh check` plus the example build, as `CONTRIBUTING.md` describes. A
regression over 20% in a benchmark blocks the change.

| milestone | phases | state |
| --- | --- | --- |
| M1 Foundations | 0–1 | done: types, `Ctx`, response, middleware |
| M2 Routing | 2–3 | done: URLs, named routes, groups, controllers, pipelines |
| M3 Serving | 4–5 | done: `App`, limits, test client, `fasthttp` adapter |
| M4 Product | 6–7c | done: middleware, request body, examples, docs, benchmarks, hot-path allocations |
| M5 Long-lived connections | 8–10 | done: takeover, `rt`, `hub`, WS, SSE |
| M6 Own transport | 12–13 | done except the TLS/HTTP-2 record (`13.5`) and the benchmark harness (`13.6`) |
| M7 Ergonomics | 14–18, 20 | done except `18.4` |
| M8 Deployment | 21 | done: the client address behind a proxy, an unbuffered event stream, the deployment docs |
| Release | 11 | done: API review, changelog, tag, VPM |

---

## Open work

### Phase 2 — deferred

- [~] **2.6 `tools/gen_routes.v` — only for large apps** — deferred indefinitely.
  For an app with ≥ ~1000 routes the hand-written enum costs two lines per route plus an O(n)
  comptime scan at startup (E55). The generator reads the route files, emits `enum Route` with
  `@[Path]` attributes, and a CI test fails when the generated file is stale. Opt-in: the
  small-app path (D38) must never depend on it.

  **Done when:** running the generator on `examples/api` reproduces the checked-in file byte for
  byte.

### Phase 13 — Own HTTP/1.1 transport

*After v0.1.0. The release ships on `fasthttp`; this milestone replaces it with a server the
project owns and compares the two on the same host before the old one is dropped.*

**Why.** `fasthttp` is the floor vix sits on (0.226 µs/req bare against 0.340 for `vix_gc`,
E121), and it brings its own reactor, its own limitations (E111, no `101`) and a connection the
hub can only borrow through a wrapper. The replacement is `viper`, `vix.viper`: the framework's
own server, not an adapter (D178). It owns the transport and keeps its own entry point and
settings, because the `Server` contract exists for a user who plugs in a transport of their own,
not for the server the framework ships. It reuses the loop substrate of phase 9 and the kit of
phase 12, and it serves the application through `App.serve_into` like any other transport.

**Depends on:** phase 12 (the kit) and phase 9 (the loop and the takeover contract).

**Files:** `viper/{viper.v,parse.v,scan.h,serve.v,worker.v}` (new), `benchmarks/`, `examples/`.

- [x] **13.1 The parser writes into `RawRequest`** (D176)
  A hand-written HTTP/1.1 parser fills `method`, `path`, `query`, the raw header block and the
  body source as subslices of the read buffer: no `net.http.parse_request` (E42), no
  intermediate struct. A chunked body is decoded in place, as `map_request` does. Every slice is
  bounds-checked first; a malformed request is a 400 on the connection, never a panic.

  **Done when:** a table test covers the request line, 40 headers, `Content-Length`, a chunked
  body, two pipelined requests and five malformed shapes; the parser is measured against the
  one it replaces on the same bytes, and the row is recorded as an `E*`.

  **State:** the parser is `viper/parse.v` over a vector scan in `viper/scan.h` (D179), with its
  tests and its benchmark in the same directory (E178). A 37 B request parses in 33 ns, a 457 B
  head with ten headers in 149 ns, a 557 B head with 21 in 202 ns, against 40, 505 and 744 ns
  for `fasthttp.decode_http_request` on the same bytes. The original target of 100 ns on 500 B
  is withdrawn: the vector scan is 33 ns of the 121 ns the C parser costs, and every alternative
  that trades structure or validation for speed measured at or below the current shape.

- [x] **13.2 The connection loop** (D176)
  One `accept` loop and `Options.workers` threads, each with the phase-9 loop and its own
  read/write buffers: keep-alive, pipelining, `Connection: close`, idle and header timeouts, and
  the peer address captured once on `accept`, so `Request.client_ip` answers without a syscall
  per request (E177). A response goes through the kit serializer into the connection's output
  buffer; `Body.File` is sendfile, `Body.Stream` is chunked and holds the connection, and
  `Takeover`/`detach` hands the fd to the handler.

  **Done when:** a socket test drives keep-alive, pipelining and a takeover on one connection;
  10k requests over 64 connections recycle every buffer and leak no memory; `App.stop` drains
  within the timeout; and the peer address is read once per connection, which the `E*` row for
  the transport shows.

  **State:** the accept loop, the per-connection read/serve/write loop, keep-alive, pipelining,
  the idle and header timeouts, the connection limit, `Text` bodies and a shutdown that closes
  the idle connections and waits for the ones in flight are in `viper/{viper.v,serve.v}`, with a
  socket test per shape in `viper/serve_test.v`. A `Stream` body is framed chunked and written
  as it is produced, a `File` body is streamed with its `Range`, `If-Range` and `416` answers
  (D182), a takeover and a detach hand the descriptor to the handler, and the soak runs 10k
  requests over 64 connections with the buffers of a finished connection reused by the next
  one. `Options.workers` is the number
  of loops, one per worker and the CPU count when unset: each loop is a `hub` and owns the
  connections it accepted, so a connection is registered on the thread that will read it and no
  state is shared between workers (D180). The buffers a connection keeps are what it will use and
  not a fixed reservation: the response buffer grows with the answer (D187) and the read buffer
  is 4 KiB until a request outgrows it (D188), and the connection a handler takes is a view of the
  accepted one rather than a copy (D189): 7 569–7 586 B for an idle connection against 69 345
  before (E186, E187).

- [x] **13.3 Limits, shutdown and transport selection** (D176)
  `Limits` are enforced before the body is read and the concurrency slot is released on every
  path. An application picks the server by calling `app.run(viper.new())`
  in place of `app.run(fast.new())`, so the handler does not change and `Options` gains no
  field. `-prealloc` stays opt-in and measured (E121).

  **Done when:** every limit trips with its status on viper too, and the e2e benchmark reports
  both transports side by side.

  **State:** the read buffer grows with the request up to the application's ceilings, so a body
  larger than the 64 KiB a connection reads at once is served and a body over `max_body_size` is
  a 413 from the declared length, before a byte of it is read; the header count and size are
  431, the connection limit is a 503 on accept. `benchmarks/e2e.v` measures both servers on the
  same routes and the same client, and an application picks viper by calling
  `app.run(viper.new())` in place of `app.run(fast.new())`. The `-prealloc`
  request scope is wired into the loop (D183), so a `-prealloc` build measures the arena the
  adapter measures. Open: the e2e row needs a quiet machine to be recorded.

- [x] **13.4 The comparison** (D176)
  `benchmarks/e2e.v` gains viper and the row is recorded against `vfast_bare`
  (0.226), `vix_gc` (0.340) and `go_fasthttp` (0.313) of E121 on the same host.

  **Done when:** the numbers are `E*` entries with the command and the flags, and a regression
  over 20% against the `fasthttp` adapter blocks the phase.

  **State:** E183 records the rerun at `72a2982`: `viper_gc` is 0.280/0.421 µs against
  0.328/0.502 for the same application on the `fasthttp` adapter, 0.303/0.492 for
  `go_fasthttp` and 0.227/0.228 for `vfast_bare`, so the own transport is 15–16% cheaper than
  the one it replaces and no regression on either route. `benchmarks/e2e.v` reports
  89.0–92.8 µs/op for both transports on the macOS host, where the client is the bottleneck,
  so the cross-framework matrix is the row that discriminates.

- [ ] **13.5 TLS and HTTP/2 stay out** (D176)
  Recorded, not built: TLS would wrap the `Conn` and put the handshake on the loop, and HTTP/2
  is a stream rather than a connection, so it is a separate adapter over the same `serve_into`.

  **Done when:** the two rows are in `v0.2 backlog` and no field was added for them.

- [ ] **13.6 The HttpArena harness** (D187, D188, D189, D190, D191, D192, D193, D194, D195, D196)
  `benchmarks/http_arena/` answers the public HTTP benchmark on `viper`, so the transport is
  compared to the other frameworks on the profiles their board runs and not only on the
  project's own rows. It is a directory and not a `benchmarks/<name>.v` program: it is a manual
  harness for a Linux host with `gcannon` and a Postgres for the two database profiles, it is
  never part of `v make.vsh bench`, and its own `check.sh` answers every route so a run cannot
  report a number for a broken server.

  **Done when:** every covered profile has a number with the command, the flags and the host;
  a profile that cannot be run is named with the reason, and the README says both.

  **State:** the app covers `baseline`, `limited-conn`, `pipeline`, `json`, `json-comp`, `async`,
  `async-db`, `fortunes` and `echo-ws`, and `check.sh` answers 19/19 with a database and 18/18
  without one (the database check is skipped). `json` is served by `vix.jsondoc`
  (D193): a document parsed into a flat tape that owns every string and number, 510 MB/s to
  parse and 288 MB/s to parse, reorder and encode against 518/274 for the old benchmark parser
  (E193), and the corpus is HttpArena's own, so `scripts/validate-json.py` passes 24/24. The
  module's public API is `Kind`, `Doc`, `Value`, `parse`, `Doc.root`, `Doc.encode`,
  `Value.kind`, `Value.len`, `Value.at`, `Value.key`, `Value.value` and `Value.swap`; it is
  the framework's standard dynamic JSON document model (D196). The framework also adds the
  built-in `vix.middleware.gzip` (D195), which `json-comp` uses through `Response.json`, and
  the core adds `vix.html_escape` (D194), shared by the error pages and the fortunes renderer.
  The
  memory work the harness drove is D187 and D188 with E185 and E186, and the `async` profile
  drove D190 with E188: the
  closure it queues on the loop outlives the request, so it is built outside the request
  arena. The same rule in the
  framework's own upgrades is D191 with E189: the websocket handshake and an SSE stream build
  what they keep on the ordinary heap, which a test that churns the worker after the upgrade
  proves on Linux, where `-prealloc` is the only backend that runs it. Open: no run on a Linux
  host yet, so no profile has a number, and the latency profiles need `zrk` in a container
  because a loopback request on the macOS host costs more system time than the request itself.

**Gate**

```
v test .
v -prod run benchmarks/e2e.v
v -prod run benchmarks/soak.v -- --seconds 60
```

### Phase 18 — Worker pool

- [~] **18.4 The queue depth** — *deferred indefinitely, no date*
  `Pool.pending() int` — the jobs waiting plus the jobs running, so a caller can answer "shed or
  wait" before `submit` refuses the work.

  Not in 0.1 because nothing reads it: `submit` already answers the only question the hot path
  asks, and the sum is the wrong number for the decision it is meant to serve (8 running with
  an empty queue and 0 running with 8 queued both read as 8). A future task revises the shape
  (`waiting()` or `stats() (waiting, running)`) and starts by naming its consumer.

### Phase 19 — Jobs — *out of v0.1.0*

A job queue with retries, scheduling and a durable store is a separate library: the store is a
database `vix` does not have, and `attempts`, backoff, `scheduled_at` and a uniqueness key are a
queue's domain. What the framework owes an application is the executor, and `pool` (D146) is it.
The tasks are kept as the record of the plan; the shape moves to the backlog as a library over
`vix.pool`. The estimate was ~400 lines.

- [ ] **19.1 Queue and store**
  `jobs.new(pool, opts)` with a `Store` interface — enqueue, take, complete, retry — and a
  `MemoryStore` as the default; a durable store is an interface a project fills.
- [ ] **19.2 Retries and scheduling**
  `attempts`, an exponential backoff, `scheduled_at`, and a uniqueness key.
- [ ] **19.3 The example**
  An example that enqueues, retries a failing job and survives a restart with the durable store
  stubbed out.

  **Done when:** a failing job is retried `attempts` times with a growing delay and then dead; a
  job scheduled in the future runs after the delay on an injected clock; a duplicate key is one
  job; `stop` drains the queue.

---

## Done

### Phase 0 — Scaffold

- [x] **0.1 Make the root a library module** — `main.v` → `examples/hello`, `module vix` at the
  root (D9, E78)
- [x] **0.2 `v.mod`** — name, version `0.0.0`, `Apache-2.0`, `dependencies: []`, no
  `min_v_version`
- [x] **0.3 Repo furniture** — `README.md`, `CHANGELOG.md` placeholder
- [x] **0.4 CI** — ubuntu + macos, V pinned to 0.5.3, fmt/vet/test/check-md/example build

### Phase 1 — Core types

- [x] **1.1 `kv.v`** — `HeaderKV`, `ParamKV`, `StateKV`; slices, never maps (D8, E44); state
  carries a type tag (D53, E70)
- [x] **1.2 `ctx.v`** — borrowed request data behind one private `&RawRequest`,
  `sizeof(Ctx) <= 384` (D37, D58, E46, E80, E120)
- [x] **1.3 Accessors** — strict `strconv` parsing, lazy per-value percent-decoding, lazy header
  list (D10, D51, E11, E81)
- [x] **1.4 Copy-on-access** — cached `bytestr()` copies plus `raw_body`/`raw_header` guarded by
  `expired` (D56, E74, E75, E77)
- [x] **1.5 `reset()`** — clears, keeps capacity (D18, E32)
- [x] **1.6 `state.v`** — `set`/`get`/`get_opt`/`app[T]` with a runtime type tag
  (D53, D62, E59, E70)
- [x] **1.7 `response.v`** — `Body = Text | File | Stream`, builders, chainable value methods
  (D13, D31, D34, D52, D63, E83)
- [x] **1.8 `error.v`** — `HttpError implements IError`, `fail`, Accept negotiation
  (D14, D66, E86, E87, E89)
- [x] **1.9 `chain.v`** — `Handler`, `Middleware`, `before`, `compose`; composed once at
  registration (D7, D43, D55, D57, E64)
- [x] **1.10 Tests and benchmarks** — one `_test.v` per file, `benchmarks/ctx.v`
- [x] **1.11 `HeaderName`** — enum spellings, `header_custom` for the rest (D67, E67)

### Phase 2 — Router

- [x] **2.1 `tree.v`** — segment trie, `child()` as the only access path (D50, E72, E93)
- [x] **2.2 Matching** — static > param > wildcard, 405 + `Allow`, strict trailing slash,
  backtracking (D10, D70, E93, E98)
- [x] **2.3 `router.v`** — generic target, `@[params] RouteOpts`, registration errors
  (D36, E51, E63)
- [x] **2.4 `route.v`** — `@[Path]` enum names, relative to the mount, namespaced by type
  (D40, E49, E57)
- [x] **2.5 `path_for`, `route_names`, `check_names`** — prebuilt name map, absolute URL behind
  `Options.base_url` (D68, D95, D96, E55, E125)
- [x] **2.7 Benchmark** — root-module `router_bench_test.v` gated by `VIX_BENCH` (E93)

### Phase 3 — Groups, pipelines, controllers

- [x] **3.1 `group.v`** — nested groups, prefix + middleware accumulation, explicit captures
  (E56, E94, D149)
- [x] **3.2 Chain assembly** — global → pipelines → groups → route → handler, composed
  once (D26, D43, E64)
- [x] **3.3 Controllers** — `@[heap]` structs with `&self` methods, no auto-registration
  (D27, E5, E76)
- [x] **3.4 Short-circuit and unwinding** — a middleware that skips `next` stops the chain;
  around layers see errors (D55, E95)

### Phase 4 — App, options, server, test client

- [x] **4.1 `app.v`** — `new[A]` with a closure anchor, `routes`, private dispatcher
  (D49, D69, E71, E97, E98)
- [x] **4.2 `options.v`** — `@[params] Options`, `VIX_*` overrides, code wins (D19, D71, E99)
- [x] **4.3 `server.v`** — `Server` interface, the adapter is a value passed to `run`, fake
  adapter in tests (D72, D73, E100)
- [x] **4.4 `test/client.v`** — `vix.test` over the public `App.serve_into` (D59, D74, E18)
- [x] **4.5 Assertions** — `status`/`text`/`json`/`header`/`raw`; a file or stream has no
  in-memory body
- [x] **4.6 Reuse proof** — two equal batches, live heap flat (D74, E101)
- [x] **4.7 `limits.v`** — body 413, headers 431, deadline 504, concurrency 503
  (D76, D94, E104, E105, E106, E123)
- [x] **4.8 Graceful shutdown** — atomic flag, watcher goroutine, bounded drain (D78, E108, E109)
- [x] **4.9 Panic recovery and hooks** — one recover frame, `error_handler`/`on_status`, no stack
  (D79, D80, D113, E107)
- [-] **4.10 Per-route body limit** — removed, superseded by D82

### Phase 5 — fasthttp adapter

- [x] **5.1 Map the request into `Ctx`** — borrowed slices, no re-parse (D81, E42, E43, E110)
- [x] **5.2 Own serializer** — one sizing pass, one write pass (D83, E112)
- [x] **5.3 `File`, `Stream`, SSE** — sendfile, takeover + chunked framing, `HEAD`
  (D84, D85, E113)
- [x] **5.4 Request scratch** — keyed per middleware, leased per request
  (D86 → D100, D65, E114, E129)
- [x] **5.5 `-prealloc` and the request arena** — one scope per request; `reuse_ctx` removed
  (D87, D93, E19, E84, E115)
- [x] **5.6 Protocol details** — automatic `OPTIONS`, 405 `Allow`, in-place dechunk, keep-alive,
  shutdown (D88, D89, E116)
- [x] **5.7 Socket tests** — keep-alive, chunked, 405, `HEAD`, range, SSE, disconnect, 10k soak
  (D90, D91)
- [x] **5.8 GC soak and e2e** — 60 s fixed rate, heap plateau; found the `json2` prealloc defect
  (D48, E117, E118, E119)
- [x] **5.9 SSE event encoding** — `SSEEvent`, `SSESender`, injection-safe framing (D132, E154)

### Phase 6 — Middleware

- [x] **6.1 `plugin/assets/`** — validators, `304`, traversal guard; the middleware form is
  superseded by the route mount (D15, D101, D102, D168, E173, E136)
- [x] **6.2 `logger/`** — flat `LogEntry`, function sink, the route pattern as id
  (D39, D106, E137, E138)
- [-] **6.3 `recover/`** — removed, superseded by D113
- [x] **6.4a `request_id/`** — `vix.uuidv7`, committed response header (D114, E144)
- [x] **6.4b Global chain** — `App.use` wraps the dispatcher, recover frame at its head
  (D115–D121, E145)
- [x] **6.4c `cors/`** — grant on every answer, preflight answered before the match (D122, E146)
- [x] **6.4d `timeout/`** — narrows the deadline, the dispatcher renders the 504 (D123)
- [x] **6.5 `assets.serve_file`** — cache layer for a file a handler names (D108)
- [x] **6.6 `assets`: the startup index** — `scan: .on`, 767 against 5281 ns (D109, E174)
- [x] **6.7 `assets`: hidden names** — dot segments refused, extensionless files served
  (D110)
- [x] **6.8 `assets`: caller-supplied encoders** — any coding, no codec imported
  (D111, E141)
- [x] **6.9 `assets`: pre-compressed sidecars** — one `lstat` (D112, E142)
- [x] **6.10 `assets`: allocation-free `Accept-Encoding`** — 39 ns and 0 B (E149)
- [x] **6.11 `assets.mount` and `assets.handler`** — route mount with a SPA fallback; no
  pre-router middleware (D168, E174)
- [x] **6.12 `ScanMode.auto`** — `mount` indexes, `handler` stays live; `on`/`off` explicit
  (D109, E174)

### Phase 6b — Request body

- [x] **6b.1 Body source and accessors** — `BodySource = Buffered | Streaming`, `body_str() !`,
  `body_reader()` (D124, E147)
- [x] **6b.2 `io.Writer` for stream producers** — `StreamProducer = fn (mut w io.Writer) !`
  (D125)
- [x] **6b.3 `multipart/form-data`** — one-pass parser, parts as views, `Part.save`
  (D127, D129, E150)
- [x] **6b.4 Body docs and example** — README section and `examples/upload`
- [x] **6b.5 `Request.json`** — decode from a view when buffered (D128, E153)
- [x] **6b.6 Body drain contract** — `body_drained`, `discard_body` (D130, E151)
- [x] **6b.7 Streamed parts spill to disk** — `MultipartOpts`, `Part.path`/`size`/`bytes`
  (D131, E152)
- [x] **6b.8 `Request.form_value`** — single-field scan, `FormValue` keeps absent vs empty
  (D169, E172)
- [x] **6b.9 Typed accessors answer a client typo with 400** — `invalid_query`,
  `invalid_path`, `invalid_form` (D171)

### Phase 7 — Examples, docs, benchmarks, CI

- [x] **7.1 Examples** — `hello`, `api`, `static`, `middleware` (D42)
- [x] **7.2 README** — quickstart and the three things that bite
- [x] **7.3 Benchmarks** — the `make bench` flow, numbers recorded as `E*`
- [x] **7.4 CI** — `v -prod test .`, a 20 s soak, narrowed `paths-ignore`

### Phase 7b — Hot-path allocations

- [x] **7b.1 The method is read from bytes** — 0 B/op on the no-read row (D140, E155, E164)
- [x] **7b.2 `header()` borrows before it copies** — 16 B/op on a hit, 0 on a miss (D140, E156)
- [x] **7b.3 Pre-seeded request slices** — 544 → 144 B/op (D139, E157, E158)

### Phase 7c — Downstream ergonomics

- [x] **7c.1 A form is one accessor** — `Form`, cached on the request (D148, E169, E170)
- [x] **7c.2 A group registers its root** — `g.get('', h)` (D149)
- [x] **7c.3 `Response.file()` sets the MIME type** — guessed at build time (D150)
- [x] **7c.4 Cookie jar in the test client** — opt-in jar, `TestResponse.cookies()` (D151)
- [x] **7c.5 Accessor contracts written down** — doc comments only
- [x] **7c.6 The redirect guard** — `url.local_path`, re-exported (D153)
- [x] **7c.7 The raw request target** — `Request.target()` (D154)
- [x] **7c.8 `delete_cookie`** — host-wide expiry (D155)
- [x] **7c.9 Seeding the cookie jar** — `Client.set_cookie` (D156)

### Phase 8 — Ownership transfer

- [x] **8.1 `Conn`, `Takeover`, `takeover`/`detach`** — sizes pinned, one owner per request
  (D133, E159)
- [x] **8.2 The adapter hands the connection over** — `ConnWrap`, the mark read before the body
  switch (D134, E160)
- [x] **8.3 The test client supplies a connection** — `MemoryConn` over two buffers (D133)
- [x] **8.4 `vix/rt`** — one thread per detached connection, tracked by the application
  (D135, E161)
- [x] **8.5 `rt.sse_head`** — the head a handler must not assemble (D138)

### Phase 9 — `vix/hub`

- [x] **9.1 The loop substrate** — epoll/kqueue by file name, self-pipe, timer heap, injected
  clock (D136)
- [x] **9.2 Connection state and backpressure** — non-blocking, bounded queue, close handshake,
  buffer free list (D137, D142, E162)
- [x] **9.3 The handler contract and pub/sub** — optional callbacks, `attach`/`publish`,
  per-callback recover (D137)
- [x] **9.4 Lifecycle** — `App.hub`, started by `run`, closed by `stop` (D136, D141)
- [x] **9.5 The soak and the numbers** — 10 000 connections, 20 000 events/s, RSS plateau (E163)

### Phase 10 — Protocols on the hub

- [x] **10.1 `plugin/ws`** — own handshake and framing, `detach` + `Hub.post`
  (D143, D144, D145, E166, E167)
- [x] **10.2 SSE on the hub** — `sse.attach`, heartbeat, pre-attach queue (D138, D147, E168)
- [x] **10.3 Custom protocols** — `examples/echo`, `examples/binary`, the runtime table in README
  (D138)

### Phase 14–17, 20 — Ergonomics

- [x] **14.1 The route table** — `RouteInfo`, `route_table()` (D158)
- [x] **15.1 The dev error page** — request identity, near patterns, no stack (D159)
- [x] **16.1 Session** — `Store` interface, signed cookie store, rotation, sweep (D160, D166)
- [x] **16.2 CSRF** — session-bound token on unsafe methods (D161, D166)
- [x] **16.3 Auth** — session id, loader, `require[T]` (D162)
- [x] **17.1 The configuration convention** — one `config()` function, no module (D163)
- [x] **20.1 The chat example** — `ws.broadcast`, rooms, presence as an application registry
  (D167)

### Phase 18 — Worker pool

- [x] **18.1 The pool** — `pool.new`, `submit`, `close`, bounded queue, 4096-worker ceiling
  (D146)
- [x] **18.2 The application owns it** — `App.pool`, closed by `stop` within the deadline (D146)
- [x] **18.3 The numbers** — a 50 ms job does not move the loop's turn (E171)

### Phase 11 — Release 0.1.0

- [x] **11.1 API review** — every `pub` symbol documented and covered; no symbol removed
  (D5, D153)
- [x] **11.2 Changelog and spec** — a 0.1.0 entry at the level of packages, R1–R8 closed with
  their state at 0.1.0, R4 recounted
- [x] **11.3 Tag and publish** — `v0.1.0` tagged and published to VPM as `nunsez.vix`

### Phase 12 — Adapter kit

- [x] **12.1 Move the serializer and the arena helpers** — `adapter/kit`, behaviour-neutral
  (D152)
- [x] **12.2 The worker-buffer contract** — `kit.Worker`, `-prealloc` lifecycle in one place
  (D139, D157)

### Phase 21 — Deployment behind a proxy

*Post-0.1 hardening. TLS and HTTP/2 stay with the proxy (D24, D54); what the framework owes the
deployment is the address of the client and a stream the proxy does not buffer.*

- [x] **21.1 `Options.trusted_proxy` and `Request.client_ip`** — a CIDR list compiled once, the
  chain walked from the right, a malformed entry failing `run` (D172, D173, D174, E176)
- [x] **21.2 `X-Accel-Buffering: no` on every event stream** — both helpers, one header (D175)
- [x] **21.3 The deployment section** — a Caddyfile, the three nginx settings a default block
  gets wrong, and the client address (D172)
- [x] **21.4 The client address in the log** — `LogEntry.client_ip`, `ip=` in the text line and
  a `client_ip` key in the JSON, empty when the adapter recorded no peer (D177, E177)

### Phase 22 — Response body buffer

- [x] **22.1 Build in-memory bodies in the response buffer** (D199, E195–E197)
  `Response.json` writes with `json2.encode_append` into a reusable `body_buf`;
  `Response.bytes`/`html_bytes` let a handler render into it, `Body.Bytes` marks the body, and
  `kit.Worker` seeds/stores/detaches the buffer. `snapshot` materializes it as `Text`, while
  gzip/logger/assets handle both variants; `benchmarks/response_body.v` is the public benchmark.

---

## v0.2 backlog

| item | source |
| --- | --- |
| `nethttp` adapter (in-process TLS, HTTP/2) | D24, D54 |
| `plugin/validate` — attribute schemas on DTOs | D32, D33 |
| OpenAPI — read-API on `Router` plus `plugin/openapi/` | D35 |
| partial hijack: the adapter writes the head, the handler the body | D133 |
| takeover on HTTP/2 — a stream, not a connection | D24, D133 |
| TLS on a detached connection | D24, D133 |
| named routes: template helpers, `path_for` in HTML | D36 |
| job queue — retries, scheduling and a durable store, as a library over `vix.pool` | D146, phase 19 |
| channel and presence — an event envelope and a member registry, over `vix.plugin.ws` and `vix.hub` | D137, D143, phase 20 |
| router memory: flat edge list with a linear→map hybrid | D50, E72 |
| per-route body limit with a streaming adapter that matches before reading | D77, D82 |
| green threads (M:N): `rt` and `hub` swap their task implementation | D65, R9, D135 |
| ranged `File` body — a slice a handler chooses (see below) | D90, E133 |
| own transport: TLS on the loop, HTTP/2 as a second adapter | D176, D24 |

---

## Deferred design notes

### Ranged file body (v0.2)

`Body.File` carries a path, so the only slice it can express is the one the request asked for.
A handler that must send bytes `[a, b)` for its own reason falls back to `Text` (a copy) or
`Stream` (chunked, one worker held).

The shape that would fix it: `File{path string, offset i64, length i64}`, with `length == -1`
meaning "to the end".

- Cost: +16 B in `File`, `Body`, `Response` and `Ctx` (E133), which breaks the pinned
  `sizeof(Response) == 128` and `sizeof(Ctx) <= 384`. Raising the budget is a decision with a
  new `E*`, not a side effect of a feature.
- The adapter needs sendfile with an offset. `fasthttp`'s deferred file streams from 0, so only
  a new transport can honour it.
- Open: two `i64` fields, or an `@[params] FileRange` the caller names?

**Gate when implemented:** `v test .` and `v -prod test .`; the sizes recorded as a new `E*`.

### OpenAPI (v0.2)

**Status: proposal.** D35 stands until the author supersedes it.

A middleware cannot generate the document: it sees neither the router nor the route table, and
a `Handler` value carries no type or attribute (E39). The document is a startup artefact served
by an ordinary route.

Shape (variant B): the read-only route table in the core (delivered by 14.1, D158) plus
`Router.pattern_for[T]`, and everything else in `plugin/openapi/`:

```v wip
@[heap] pub struct Doc // required: the methods return &Doc (E4, E5)
pub fn new() &Doc
pub fn (mut d Doc) operation(method vix.Method, pattern string, opts OperationOpts) &Doc
pub fn (mut d Doc) request[B](method vix.Method, pattern string) &Doc
pub fn (mut d Doc) response[S](method vix.Method, pattern string, opts ResponseOpts) &Doc
pub fn (d &Doc) check(app &vix.App, strict bool) !void
pub fn (d &Doc) build() Spec
```

Several statuses are repeated generic calls, which is why attributes were rejected (E37). Field
constraints come from typed attributes shared with `plugin/validate` (D32). Two verified traps:
iterate with `$for a in f.attributes`, never `for`; and `f.typ` is a numeric TypeID with no
public name mapping, so a nested array of structs stays `array` without `items`.

Open before it becomes a decision: supersede D35 or keep the builder and accept R8 drift; where
the constraint schemas live; whether `strict` is the default; one content type per status or
several; JSON only or YAML too.

**Gate when implemented:** `v test .`; `check` fails on an undocumented route and on a
documented route that does not exist; `pattern_for` survives a group prefix; a `-prod` build of
an example that serves the document.
