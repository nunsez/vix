# vix — Roadmap

`v0.5.0` is prepared; `v0.1.0`–`v0.4.0` are released. Phases 0–18 and 20–23 are complete
except the open items below; the detailed history lives in `CHANGELOG.md` and
`SPECIFICATION.md`. Phase 19 stays a library over `vix.pool`.

Decisions are `D*`, measured facts `E*` in `SPECIFICATION.md`. Gate: `v make.vsh check` plus
the example build; a regression over 20% in a benchmark blocks the change.

## Open work

### Phase 23 — Heap-only request path and lane buffers

- [x] **23.1 Remove `-prealloc` and pool `viper` buffers** — D234, D235, E232–E236.
  Done when the gate and example build are green and the 60 s soak passes.

### Phase 24 — Transport and WebSocket hot paths

- [x] **24.1 Retain grown read buffers and grow to a declared body** — D244, E249.
- [x] **24.2 Fast WebSocket frame validation, unmasking and loop output copy** — E250.
  Done when the gate and example build are green and the frame benchmark is recorded.

### Phase 2 — deferred

- [~] **2.6 `tools/gen_routes.v` — only for large apps** — deferred indefinitely.
  Generates the route enum and `@[Path]` attributes for apps with ~1000+ routes (E55, D38);
  the small-app path must never depend on it. Done when the generator reproduces
  `examples/api`'s checked-in file byte for byte.

### Phase 18 — Worker pool

- [~] **18.4 The queue depth** — deferred indefinitely. `Pool.pending()` has no consumer yet;
  a future task names the consumer and chooses `waiting()` or `stats() (waiting, running)`.

### Phase 19 — Jobs — *out of 0.1.0 and 0.2.0*

A job queue with retries, scheduling and a durable store is a separate library over
`vix.pool`; the shape is in the backlog.

- [ ] **19.1 Queue and store** — `jobs.new(pool, opts)` over a `Store` interface; `MemoryStore`
  default, durable store supplied by the project.
- [ ] **19.2 Retries and scheduling** — `attempts`, exponential backoff, `scheduled_at`,
  uniqueness key.
- [ ] **19.3 The example** — enqueue, retry a failing job, survive a restart with a stubbed
  durable store.

## Backlog

Deferred past 0.2.0; D24, D33, D35 and D50 named v0.2 before the release scope was fixed
(D200).

| item | source |
| --- | --- |
| `nethttp` adapter (in-process TLS, HTTP/2) | D24, D54 |
| `plugin/validate` — attribute schemas on DTOs | D32, D33 |
| OpenAPI — read-API on `Router` plus `plugin/openapi/` | D35 |
| partial hijack: the adapter writes the head, the handler the body | D133 |
| takeover on HTTP/2 — a stream, not a connection | D24, D133 |
| named routes: template helpers, `path_for` in HTML | D36 |
| job queue — retries, scheduling and a durable store, as a library over `vix.pool` | D146, phase 19 |
| channel and presence — an event envelope and a member registry, over `vix.plugin.ws` and `vix.hub` | D137, D143, phase 20 |
| router memory: flat edge list with a linear→map hybrid | D50, E72 |
| per-route body limit with a streaming adapter that matches before reading | D77, D82 |
| green threads (M:N): `rt` and `hub` swap their task implementation | D65, R9, D135 |
| ranged `File` body — a slice a handler chooses (see below) | D90, E133 |
| own transport: HTTP/2 as a second adapter | D176, D24 |

## Public API added by D227 (native TLS)

- `viper.Options`: `addr` (required), `tls_cert`, `tls_key`.
- `fast.Options`: `addr` (required); `fast.new(opts)` returns `vix.Server`.
- `App.run(servers ...Server) !` (one or more adapters).
- `hub.Codec`, `hub.CodecProvider`, `hub.CodecStatus`, `hub.CodecResult`.
- `vix.ConnReleaser`.

## Public API added by D247 (monotonic timers)

- `hub.duration_ns(d time.Duration) i64`.

## Public API added by D248 (WebSocket churn fast path)

- `ws.WsHandler.capture_request`: opt in to copying the handshake request into
  `Ws.request`; default false.

## Deferred design notes

### Ranged file body (after 0.2)

`Body.File` carries only a path, so a handler cannot choose `[a, b)`. Shape:
`File{path string, offset i64, length i64}` (`length == -1` to the end). Cost: +16 B in
`File`/`Body`/`Response`/`Ctx` (E133), which raises the pinned size budget; `viper` already
has sendfile, `fasthttp` streams from 0. Open: two `i64` fields or `@[params] FileRange`.

### OpenAPI (after 0.2)

**Status: proposal.** The builder decision in D35 stands; its v0.2 date is superseded by D200.
The document is a startup artefact served by an ordinary route, built from `route_table()` plus
`Router.pattern_for[T]`, with the rest in `plugin/openapi/` (`Doc`, `operation`, `request[B]`,
`response[S]`, `check`, `build`). Field constraints come from the attributes shared with
`plugin/validate` (D32). Open: keep the builder or supersede D35; schema location; strict
default; status content types; JSON or YAML. Gate: `v test .`; `check` fails on missing or
stale routes; `pattern_for` survives group prefixes; a `-prod` example serves the document.
