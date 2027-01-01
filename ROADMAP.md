# vix — Roadmap

`v0.5.0` is prepared; `v0.1.0`–`v0.4.0` are released. Phases 0–18 and 20–24 are complete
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

### Phase 25 — Transport split and HTTP/2

- [x] **25.1 Decisions and public API for the split** — D249–D253.
  Fixed in `SPECIFICATION.md` and `ROADMAP.md`; docs check green.
- [x] **25.2 Split `viper` into `socket_server` and `http1`** — D249, D251.
  Move listeners, workers, TLS, buffers and lifecycle into `socket_server`; move the
  parser, framing, response writer and takeover into `http1`; remove `viper` and update
  examples, benchmarks and tests. Done when the gate, example build and HTTP/1
  benchmarks are green within 20%.
- [x] **25.3 Unix listeners and protocol selection** — D250, D251.
  Add `Address = Tcp | Unix`, Unix bind/accept/cleanup and tests; make TLS ALPN a
  configured list. Done when Unix socket and ALPN tests pass and HTTP/1 runs through the
  protocol seam.
- [x] **25.4 HTTP/2 codec** — D252.
  Implement frames, HPACK (static/dynamic tables, Huffman), settings and unit tests
  against RFC vectors; no server integration yet. Done when the codec tests and
  microbenchmarks pass.
- [x] **25.5 HTTP/2 connection and request/response** — D251, D252.
  Implement connection/stream state, SETTINGS/PING/WINDOW_UPDATE/RST_STREAM/GOAWAY,
  request mapping, buffered and streamed bodies, in-memory responses, TLS ALPN `h2`
  and h2c prior knowledge. Done when single-stream and multiplexed socket tests pass.
- [x] **25.6 Full multiplexing, streaming, h2c Upgrade and takeover** — D252, D253.
  Concurrent interleaved streams, flow-controlled `Stream`/`File` responses, trailers,
  request-task executor seam, stream-scoped takeover/detach, HTTP/1.1 Upgrade h2c with
  stream 1 and mixed ALPN listeners. Done when flow-control, Upgrade, takeover and
  M:N ownership tests pass.
- [x] **25.7 Hardening and acceptance** — D249–D253.
  h2spec/curl smoke, malformed-input and shutdown-race tests, memory/soak runs,
  benchmarks recorded as `E*`. Done when `v make.vsh check`, the example build and the
  required benchmarks are green.

### Phase 26 — Routing defaults and request middleware

- [x] **26.1 HEAD-to-GET fallback** — D258.
  Route `HEAD` to the `GET` route by default, list `HEAD` in `Allow`, and add the
  `Options.head_to_get` opt-out. Done when dispatcher, adapter and opt-out tests pass.
- [x] **26.2 Security headers middleware** — D259.
  Add `vix.middleware.security_headers` with safe defaults, opt-in CSP, Permissions-Policy
  and HSTS, and startup validation. Done when success, error, panic and 404 tests pass.
- [x] **26.3 Rate limiting middleware** — D260.
  Add `vix.middleware.rate_limit` with a fixed window, bounded key map, committed rate-limit
  headers and a 429. Done when window, key, eviction and error tests pass.
- [x] **26.4 Trailing-slash middleware** — D261.
  Add `vix.middleware.trailing_slash` with remove/add modes, configurable status and query
  preservation. Done when redirect, mode and status tests pass.

### Phase 27 — DTO validation

- [x] **27.1 `plugin/validate`** — D270, E275.
  Attribute-per-rule schemas, `Set` with custom validators and `FieldContext`, compile-time
  rule/type checks (no manual `check[T]`), cross-field rules, nested array validation,
  query/form repeated and indexed arrays, cached required-tree JSON scan with array
  paths and escaped keys, typed `SameAs`, `OneOf`/`UUID`/`URL`/`Pattern`, split
  benchmark, typed issue params and per-request `MessageResolver`, exact narrow-integer
  range checks, `Pattern` startup schema validation and thread-safe caching, optional
  nested struct/array validation and binding including arrays of optional elements,
  escaped-key surrogate pairs, concurrency tests, example and benchmark.

### Phase 28 — OpenAPI

- [x] **28.1 `plugin/openapi`** — D273 (supersedes D272).
  Schema-driven OpenAPI 3.1 JSON from `route_table()`, `route_for[T]`, `App.base_url()` and
  the validation schemas; clean routers with generator functions, `Doc.generate`/
  `generate_at`/`skip`/`skip_at`, strict `build` with rollback and coverage checks, full
  document metadata/security/parameters/requests/responses, schema metadata overrides,
  `Document.write`, `-prod` example serving the document, tests and docs.

### Phase 29 — Ranged `File` body

- [x] **29.1 Handler-selected file ranges** — D277 (supersedes the fast stub clause of
  D276, which superseded D275 and D274), E279, E280, E281, E282, E283.
  `FileRange`, `File.range`, `Response.file_range`, HTTP/1 sendfile slices, HTTP/2
  `Range`/`If-Range`/`Accept-Ranges`/`Content-Range`/`HEAD`/`416` parity, validation and
  size budget. Done when the transport tests, benchmarks and size pins are green.

### Phase 30 — Background services

- [x] **30.1 `App.services` shutdown hook** — D279.
  `Service{name, start, stop(timeout)}`, `App.services`, unique non-empty names, start
  before adapters, reverse-order stop after the transport/detached/hub and before the worker
  pool, serialized start/stop, recovered panics, enforced stop timeout, aggregated errors and
  tests for every path.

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
| partial hijack: the adapter writes the head, the handler the body | D133 |
| named routes: template helpers, `path_for` in HTML | D36 |
| job queue — retries, scheduling and a durable store, as a library over `vix.pool` | D146, phase 19 |
| channel and presence — an event envelope and a member registry, over `vix.plugin.ws` and `vix.hub` | D137, D143, phase 20 |
| router memory: flat edge list with a linear→map hybrid | D50, E72 |
| per-route body limit with a streaming adapter that matches before reading | D77, D82 |
| green threads (M:N): `rt` and `hub` swap their task implementation | D65, R9, D135 |

## Public API added by D227 (native TLS)

- `viper.Options`: `addr` (required), `tls_cert`, `tls_key`.
- `App.run(servers ...Server) !` (one or more adapters).
- `hub.Codec`, `hub.CodecProvider`, `hub.CodecStatus`, `hub.CodecResult`.
- `vix.ConnReleaser`.

## Public API added by D247 (monotonic timers)

- `hub.duration_ns(d time.Duration) i64`.

## Public API added by D248 (WebSocket churn fast path)

- `ws.WsHandler.capture_request`: opt in to copying the handshake request into
  `Ws.request`; default false.

## Public API added by D249–D253 (transport split and HTTP/2)

- `socket_server.Address`: `Tcp{host, port}` and `Unix{path}`; helpers
  `socket_server.tcp(host, port)` and `socket_server.unix(path)`.
- `socket_server.TlsConfig`: `cert`, `key`, `alpn []string`; `socket_server.Options.tls`.
- `socket_server.Options`: `listen []Address`, buffers, `max_conns`, timeouts,
  `tls TlsConfig`, `unlink_existing`.
- `socket_server.Protocol`: the per-connection protocol seam.
- `http1.new(opts socket_server.Options) &http1.Server`.
- `http2.Options` embeds `socket_server.Options` and adds HTTP/2 settings;
  `http2.new(opts http2.Options) &http2.Server`.
- Concrete `Server` types expose `bound_addr()` and `live()`; `new_server` is internal.
- `vix.Options.addr`, `VIX_ADDR` and `App.listen` are removed; the listener address
  lives in the transport constructor (D257).
- Stream-scoped `vix.Conn` for HTTP/2 takeover/detach.

## Public API added by D258–D261 (routing defaults and request middleware)

- `vix.Options.head_to_get ?bool`: HEAD-to-GET fallback, enabled when unset.
- `vix.middleware.security_headers`: `SecurityHeadersOpts`, `new`.
- `vix.middleware.rate_limit`: `RateLimitOpts`, `new`.
- `vix.middleware.trailing_slash`: `TrailingSlashMode`, `TrailingSlashOpts`, `new`.

## Public API added by D270 (DTO validation)

- `vix.FieldError` and the optional `fields` list on `vix.HttpError`/`vix.FailOpts`.
- Field rule attributes: `validate.Required`, `Min`, `Max`, `MinLen`, `MaxLen`,
  `Email`, `UUID`, `URL`, `Pattern`, `OneOf` (repeatable), `Custom` (repeatable),
  `SameAs`, `RequiredIf` (repeatable); the example shows the
  `import vix.plugin.validate as v` short form.
- `validate.CustomValidator`, `validate.FieldContext`, `validate.Set`,
  `validate.new_set`, `validate.FieldKind`, `validate.FieldSchema`, `validate.Schema`.
- `validate.Issue`, `validate.IssueParam`, `validate.ParamValue`,
  `validate.MessageResolver`, and `validate.Set.with_messages` for per-request
  localization; `validate` stays independent of any i18n package.
- `validate.Set.validate/json/query/form/bind_json/bind_query/bind_form`, the
  no-custom package functions, and `validate.schema[T]`, `validate.validation_error`.

## Public API added by D273 (OpenAPI)

- `vix.Router.route_for[T]`, `vix.App.route_for[T]` and `vix.App.base_url()`: route-table
  lookup by route name with group prefixes, and the configured base URL.
- `validate.Schema.kind`, `validate.Schema.optional`, `validate.Schema.items`,
  `validate.FieldSchema.type_name` and `validate.FieldSchema.optional` for top-level shapes,
  nested components and nullable fields.
- `vix.plugin.openapi`: `Doc`, `new`, `DocOpts`, `Generator`, `Doc.generate`, `Doc.generate_at`,
  `Doc.skip`, `Doc.skip_at`, `Doc.operation`, `OperationOpts`, `Doc.schema`, `SchemaOpts`,
  `FieldOpts`, `field`, `file`, `Contact`, `License`, `ExternalDocs`, `Server`,
  `ServerVariable`, `Tag`, `SecurityScheme`, `SecuritySchemeKind`, `SecurityLocation`,
  `SecuritySchemeRef`, `SecurityRequirement`, `security_requirement`, `security_all`,
  `api_key`, `http_basic`, `http_bearer`, `http_scheme`, `oauth2`, `open_id_connect`,
  `mutual_tls`, `OAuthScope`, `OAuthFlow`, `OAuthFlows`, `request[B]`, `form[B]`,
  `multipart[B]`, `RequestSpec`, `RequestOpts`, `FormOpts`, `response[S]`, `ResponseSpec`,
  `ResponseOpts`, `Empty`, `response_header[T]`, `ResponseHeaderSpec`,
  `ResponseHeaderOpts`, `query[B]`, `QuerySpec`, `path[B]`, `PathSpec`, `header[B]`,
  `HeaderSpec`, `cookie[B]`, `CookieSpec`,
  `Doc.build`, `Document`, `Document.write`.

## Public API added by D276 (ranged file body)

- `vix.FileRange{offset, length}`: `length == -1` runs to EOF; the zero value is the whole
  file.
- `vix.File.range`: the byte slice a `File` body serves.
- `vix.Response.file_range(path, range)`: builder for a ranged file body.

## Public API added by D279 (background services)

- `vix.Service`: `name() string`, `start() !` and `stop(timeout time.Duration) !`.
- `vix.App.services(list ...Service) &App`.
