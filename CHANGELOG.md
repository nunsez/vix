# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Changes are recorded under *Unreleased* and move under a version when it is released.

## [0.7.0] - 2027-01-02

### Added

- **HTTP/2 transport (`vix.http2`).** A dependency-free implementation of frames and HPACK with
  multiplexing, per-stream and connection flow control, consumer-driven receive backpressure,
  SETTINGS/PING/WINDOW_UPDATE/RST_STREAM/GOAWAY/CONTINUATION, trailers, header and body limits,
  streaming request bodies and `Stream`/`File` responses. It serves h2 over TLS ALPN, h2c prior
  knowledge and `Upgrade: h2c` with stream 1 takeover, and routes request tasks through the
  `vix.TaskExecutor` seam so they can migrate across threads (D252, D254, D255, D288).
- **Transport split into `vix.socket_server`, `vix.http1` and `vix.http2`.** `socket_server` owns
  listeners, loops, TLS/ALPN, buffers, timeouts and lifecycle through a protocol seam; `http1`
  and `http2` own their protocol handling (D249).
- **Unix listeners and configurable ALPN.** `socket_server.Address` is `Tcp | Unix`; TCP accepts
  port 0 for an ephemeral port, Unix supports `unlink_existing` and removes only the socket it
  created, and `TlsConfig.alpn` is a configured list defaulting to `['http/1.1']` for `http1`
  and `['h2', 'http/1.1']` for a TLS-enabled `http2` (D250, D251).
- **`vix.plugin.validate`.** Attribute-based DTO validation from JSON, query strings and forms:
  `Required`, `Min`/`Max`, `MinLen`/`MaxLen`, `Email`, `Custom`, `SameAs`, `RequiredIf`, `OneOf`,
  `UUID`, `URL` and `Pattern`. It validates nested and optional containers, cross-field rules and
  repeated/indexed query and form keys, supports per-request message resolvers and reports
  failures as 422 `validation_failed` with structured field errors (D270).
- **`HEAD` falls back to the `GET` route by default.** The dispatcher lists `HEAD` in `Allow`
  and routes `HEAD` to the `GET` handler unless an explicit `HEAD` route exists; set
  `Options.head_to_get: false` to require an explicit route (D258).
- **`vix.middleware.security_headers`.** Writes `X-Content-Type-Options`, `X-Frame-Options` and
  `Referrer-Policy` by default, with opt-in CSP, Permissions-Policy and HSTS (D259).
- **`vix.middleware.rate_limit`.** Fixed-window per-key limiter with committed rate-limit
  headers, a bounded key map and a 429 `rate_limited` response (D260).
- **`vix.middleware.trailing_slash`.** Opt-in canonical-path redirects with remove/add modes,
  configurable 3xx status and query preservation (D261).
- **`vix.plugin.openapi`.** Schema-driven OpenAPI 3.1 JSON documents built from
  `route_table()`, `Router.route_for[T]`/`App.route_for[T]`, `App.base_url()` and the
  validation schemas; clean routers with per-route generator functions,
  `Doc.generate`/`generate_at`/`skip`/`skip_at`, strict `build` with rollback and coverage
  checks, full document metadata/security/parameters/requests/responses, reusable
  `doc.schema[T]` field metadata, nested `components.schemas` refs, nullable optional fields,
  standard `RequiredIf` conditionals, `Document.write` serving the JSON, with
  `examples/openapi` (D273, supersedes D272).
- **Background services.** `App.services(list ...Service)` registers named services with
  `start()`/`stop(timeout)` hooks; `run` starts them after the hub and before transports accept,
  stops started services in reverse order inside the shutdown deadline, and rejects empty or
  duplicate names (D279).
- **Ranged file bodies across transports.** `Range`/`If-Range` handling is shared by HTTP/1 and
  HTTP/2 with sendfile slices, `File.range`/`Response.file_range`, `Accept-Ranges` policy and
  `416` parity; overflowing range bounds saturate, and `File` streaming seeks once (D276–D278).
- **Standard headers in `HeaderName`.** Adds `retry_after` and the standard security headers
  `content_security_policy`, `permissions_policy`, `referrer_policy`,
  `strict_transport_security`, `x_content_type_options` and `x_frame_options`.
- **Cookie and header helpers.** `Response.delete_cookie` accepts `CookieOpts` so a deletion
  carries the cookie's `path`, `domain`, `secure`, `http_only` and `same_site`; `Request.cookie_opt`
  distinguishes an absent cookie from an empty one; `Response.header_values_custom` and
  `Response.redirect_with` round out the response API; `App.use` and `App.routes` return the app
  for chaining (D283, D285).

### Changed

- **Transport configuration lives in the constructor.** `socket_server.TlsConfig` groups TLS
  settings under `Options.tls`, `http1.new` takes `socket_server.Options`, and `http2.Options`
  embeds it. `vix.Options.addr`, `VIX_ADDR` and `App.listen` are removed; listener addresses are
  passed only to the transport constructor (D256, D257).
- **`Options.trusted_proxy` is optional.** Leaving it unset preserves the configured list, while
  an explicit empty slice clears it; `Options.from_lookup` now also rejects a negative
  `shutdown_timeout` set in code (D284).
- **Sources moved under `src/`.** `v.mod` declares `base_url: 'src'` and `vix/alias.v` aliases
  the `vix` import path to `src/`, keeping the module independent of the checkout name (D290).
- **Examples use `http1`.** Every example builds against the supported transports instead of
  the removed `adapter.fast`, and the examples are covered by tests.
- **Project scope and documentation.** `vix` is defined as a thin HTTP framework with optional
  plugins and middleware; `ROADMAP.md` is retired and `SECURITY.md` documents supported versions
  and vulnerability reporting (D280, D281).

### Fixed

- **Malformed cookie and header inputs are rejected safely.** Signed session cookie fields are
  checked as base64url before decoding, response header rewrites stay in bounds for a malformed
  header block, `find_cookie` trims tabs as well as spaces, and the test client keeps same-name
  cookies on different paths (D286).
- **Request and response hardening.** Custom response header names must be HTTP tokens and
  transport headers are skipped before value validation; chunked request bodies exclude framing
  overhead from `max_body_size`; session TTLs below one second fail, `MemoryStore.new` returns
  an error, revoked signatures are capped and `auth.logout` rotates the CSRF token; expired
  request accessors fail instead of reading stale data, and invalid response headers downgrade
  to a 500 before headers are sent (D287, D288).
- **HTTP/2 protocol hardening.** A received GOAWAY records `last_stream_id` and refuses higher
  streams with REFUSED_STREAM; accumulated HEADERS/CONTINUATION fragments are bounded; request
  headers reject duplicate, empty or mismatched `:authority`/`host` and invalid methods or
  schemes; h2c upgrades strip connection-specific headers and replace framing with a canonical
  `Content-Length`; body and flow-control waits use timed channels instead of 1 ms polling, and
  frame serialization failures close the connection (D288, D289).
- **Linux kTLS TLS fixes.** `TlsConn` captures the negotiated ALPN before kTLS releases the
  mbedTLS context, and kTLS RX no longer enables opportunistic zero-copy padding, so two TLS
  records in one receive no longer corrupt plaintext.

### Removed

- **`vix.adapter.fast` and the `fasthttp` transport.** The legacy adapter, its tests and
  benchmarks are removed; `http1` and `http2` are the supported transports (D278).
- **`viper`.** The monolithic transport is replaced by `socket_server`, `http1` and `http2`
  (D249).

## [0.6.0] - 2026-12-31

### Added

- **Zero-copy request and response paths.** `Request.body_bytes()` returns a buffered body as
  a view of the adapter buffer, `Request.body_reader()` returns a concrete `BodyReader`, and
  `Response.bytes_view()` sets a request-scoped `BytesView` body without copying, and `Body`
  gains the `BytesView` variant (`Response.snapshot()` materializes it as `Text`). The
  transport surface adds `kit.ResponseBody` and `kit.write_response_head_dated()`: `viper`
  writes the head and body with one scatter-gather call and copies the remainder into its
  output buffer on a partial write or block (D242, D243).
- **Optional OpenSSL TLS backend in `viper`.** Building with `-d vix_openssl` selects the
  system OpenSSL record layer; the default build stays on bundled mbedTLS with the Linux kTLS
  path. Both backends share the TLS contract, and their state is isolated by
  compile-time-selected files (D245).

### Changed

- **`viper` validates the HTTP/1.1 request head strictly before dispatch.** Exactly one
  non-empty `Host` matching the RFC 3986 allowlist, an absolute-form target normalized to its
  path and authority, an RFC 9110 method token, a visible-ASCII target, no NUL or bare CR in
  the header block, a 400 for an overflowing chunk size, and `Expect: 100-continue` answered
  with an interim `100 Continue` (D237).
- **`vix.middleware.gzip` uses its own pure-V DEFLATE encoder.** It is ~1.6x faster and ~11%
  smaller at the default level, which changes from 6 to 4, and it sends the original body
  when gzip would not shrink it (D238, D239, D240, D241, D246).
- **`viper` retains grown read buffers.** A released read buffer up to
  `max(read_buffer, 128 KiB)` stays in the lane pool within its 512 KiB budget, and a
  non-chunked body grows directly to its declared `Content-Length` (D244).
- **WebSocket handshake and frame paths allocate less.** `WsHandler.capture_request`
  defaults to `false`, so `Ws.request` is empty unless a handler opts in; the handshake
  validates the key, computes the accept digest and builds the 101 head on the stack, `Ws`
  objects are reused from a bounded per-route free list, `Ws.pending` starts empty, and frame
  validation and unmasking are faster without a per-frame unmask allocation.
  `RawRequest.remote_addr` is a zero-copy view valid for the connection lifetime, and
  `Request.client_ip()` may return a view of it, so a caller must copy it before retaining it
  past the request (D248).
- **Hub timers use a monotonic nanosecond clock and sub-millisecond waits.** `Hub.now()`/
  `HubOpts.now` and timer deadlines are monotonic ns, Linux waits with `epoll_pwait2`
  (per-loop fallback to `epoll_wait`), and BSD/macOS pass a `timespec`; wall-clock time
  remains only in the `Date` header. Each timer leaves the heap before its callback runs, a
  timer added by a callback waits for the next turn, and the loop flushes timer writes at the
  end of the turn. `hub.duration_ns` exposes the non-negative duration conversion (D247).
- **Hub client and loop output paths do less per operation.** A client caches its descriptor
  and watch interest, and loop-owned writes take a tighter fast path.

### Fixed

- **`viper` builds on macOS again.** The kTLS source lives in the platform-selected
  `src/http1/tls_linux.v` and its body is guarded by `$if !vix_openssl`, so V 0.5.3 does not compile
  Linux-only declarations on macOS or in the OpenSSL build.

## [0.5.0] - 2026-12-28

### Added

- **`Ctx.clear_after_response()`.** Adapters call it after serialization to drop the
  response body, cached request strings, form, raw pointer and borrowed slices while
  keeping the context's expiry guard armed, so an idle keep-alive connection retains
  no per-request value.
- **`kit.Worker.free()`.** Releases the reusable scratch arrays when an execution lane
  stops (explicitly in a no-GC build, through the collector in a GC build).

### Removed

- **`-prealloc` and the request-arena machinery are removed.** `vix` always allocates on the
  ordinary heap: `Ctx.heap`/`HeapScope`, `kit.arena_*`, `kit.Worker.stable_path`/`path_buf`,
  `internal.heap.begin`/`end`, the prealloc-only tests are gone. `Ctx` shrinks from 448 to
  440 bytes. A `-prealloc` build now fails at compile time with a clear error (D234).

### Changed

- **`viper` lends its buffers per worker lane.** A connection holds no read, output or scratch
  buffer while idle: read and output buffers come from per-lane pools and return when the
  parser is idle or the response is flushed, and one `kit.Worker` scratch is reused sequentially
  by the lane instead of one per connection. Oversized buffers and buffers over a pool's
  512 KiB budget are dropped, and the finished-connection pool is capped at 256 objects per
  lane so a connection burst does not pin every `LoopConn` (D235). A 100-connection burst of
  32 KiB responses leaves about 0.5 MiB per lane retained and releases the rest (E236).

## [0.4.0] - 2026-12-27

### Added

- **`vix.jsondoc` reuses a document across requests.** `Doc.parse` reuses buffers,
  `Doc.encode_append` writes into a caller's buffer, and `Doc.reset` keeps capacities. `Doc`
  implements the scratch contract; after warmup parse and encode allocate nothing.
- **Native TLS in `viper`.** `viper.Options.tls_cert`/`tls_key` enable TLS 1.2/1.3 with AEAD
  suites; Linux uses kTLS when available (`VIX_NO_KTLS=1` disables it). `takeover`, `detach`,
  `rt.serve`, WebSocket and SSE work over TLS through `hub.Codec`, `hub.CodecProvider`,
  `vix.ConnReleaser` and `Ctx.serving_loop()`.
- **`vix.hub.Pool` spreads connections over several loops.** `hub.new_pool(opts)` creates
  `HubOpts.workers` loops; `App.hub` returns `&hub.Pool`. `ws.new(handler)` uses the serving
  loop, `ws.new_on(pool, handler)` names a pool explicitly, and `ws.broadcast`/`sse.attach`
  take `&hub.Pool`. `viper` shares the application's pool loops.
- **Middleware factories receive the application.** `vix.Middleware` is `fn (app &App) Layer`;
  `vix.middleware(layer)` wraps a stateless layer, `vix.before` returns a `Middleware`,
  `compose(chain, app, handler)` resolves once, and `compose_layers(chain, handler)` composes
  resolved layers. Raw middleware functions need `vix.middleware(...)`; app-aware factories
  such as gzip need an `App`-owned router.
- **`vix.middleware.gzip` reuses its compressor.** `gzip.new()` registers per-request scratch
  through `App.scratch`, accepts level 0-9, and compresses through `compress_gzip_into` into
  the response buffer. `GzipOpts.scratch_buffer_max` caps the retained `Bytes` output buffer
  (zero unbounded, negative rejected).
- **`Request.body_i64`.** Strict signed 64-bit body parse; malformed or overflowing input is
  `400 invalid_body`.
- **Fixed-width typed accessors and `form_str`.** `query_i32`/`query_i64` and matching
  `param_*`/`form_*` accessors return an `HttpError` and replace `query_int`, `param_int` and
  `form_int`. `form_str` reads one field permissively; `form_value` still distinguishes absent
  from empty.

### Changed

- **Transport constructors take the listener address; `App.run` takes one or more servers.**
  `viper.Options.addr` and `fast.Options.addr` are required; `App.listen`/`Options.addr` no
  longer feed either transport. `App.run(servers ...Server)` launches plain and TLS listeners
  together.
- **`viper` accepts on worker loops on Linux.** Each worker binds its own `SO_REUSEPORT`
  listener with a 4096-entry backlog; accepted sockets are non-blocking, close-on-exec and
  `TCP_NODELAY`. macOS and the BSDs keep the accept loop.
- **`viper.Options.max_conns` is opt-in.** Zero means unlimited and skips the connection
  counter; a positive value enforces the limit with 503.
- **Per-lane request scratch.** `ScratchStore` replaces the process-wide leased pool; each
  adapter lane owns one store, so the request path takes no lock.
- **`Limits.max_concurrent` is removed.** The `viper` worker pool is the concurrency bound;
  other transports use middleware for load shedding.
- **Shutdown drains by ownership.** `InflightCounter` is removed; each transport joins its own
  request and connection tasks. Direct `serve`/`serve_into` calls are not tracked by `App.stop`.
- **`Server.shutdown` takes a deadline and reports a timeout.** Signature is
  `shutdown(timeout time.Duration) !`; it returns success only when quiescent.
- **Header-handling middleware avoids copies.** CORS, request-id and gzip scan headers in place
  instead of copying values they inspect or echo.
- **Hub timer index and loop writes.** Timers use an open-addressing table instead of a map,
  and loop-owned writes flush without `Client.lock`.

### Fixed

- **Default worker count respects the process affinity mask.** Linux resolves it from
  `sched_getaffinity`, other platforms from `runtime.nr_cpus()`; counts above `max_workers` are
  rejected.
- **`viper` connection ids no longer collide with hub client ids on a shared loop.**
- **`viper` releases connection memory under `-prealloc`.** Accepted `net.TcpConn` objects and
  peer addresses are freed on close or recycle.
- **The hub default clock reads UTC.** This avoids the `localtime_r` lock under concurrent
  workers; deadlines remain epoch milliseconds.

## [0.3.1] - 2026-12-19

### Fixed

- **Hub timers and `viper` connection views under `-prealloc`.** The hub timer index grows on
  the ordinary heap when timers are added, cancelled or fired, and `viper` allocates the
  connection object on the heap so the collector keeps it alive while the worker uses it.
- **A stale hub watch after its descriptor was closed.** `Hub.unwatch` drops the watch maps
  before deleting from the backend, and `epoll`/`kqueue` deletion treats an already-closed
  descriptor as gone. A reused descriptor is no longer rejected as already watched.
- **The `viper` prealloc test server thread is joined on shutdown.** The test main thread can
  no longer exit and free the arena while the server thread is still pushing its shutdown
  message, which caused an intermittent empty panic on Linux amd64.
- **The WebSocket attach queue under `-prealloc`.** `ws.new` allocates the queue and its
  closures on the ordinary heap so the collector sees the queued connections and `Ws` values.
  A queue in the arena let the collector reuse a `Ws` while it waited for attach, crashing the
  hub under WebSocket churn.

## [0.3.0] - 2026-12-18

### Added

- **`Options.body_buffer_max`.** Caps a GC-retained `Bytes` body buffer after serialization:
  zero resolves to 256 KiB, a negative value fails `App.run`, and the limit does nothing under
  `-prealloc` where the buffer is arena-owned. `kit.WorkerOpts` configures the same limit on a
  worker through `kit.new_worker(opts)` or `Worker.configure`.
- **`Response.text` and `Response.html` accept custom `str()` values.** Both take any type with
  `str() string` and call `str()` themselves. A `string` is used directly because `string.str()`
  clones the body; other types go through `str()`, and the string path stays allocation-free.
- **HTML render socket benchmark.** `benchmarks/html_render.v` compares `html` and `html_bytes`
  over loopback under GC and `-prealloc`; `benchmarks/wire` gains pipelining helpers.

### Changed

- **`kit.new_worker` takes `WorkerOpts`.** Adapters create workers with
  `kit.new_worker(kit.WorkerOpts{})`; `Worker.configure` updates the body-buffer policy on a
  worker created before the application options are known.

### Fixed

- **`-prealloc` hub and WebSocket allocations.** Hub and WebSocket reuse per-connection buffers
  and allocate nothing per frame; the hub, its maps and slices, `Client` and its buffers live on
  the ordinary heap and are released when the connection finishes, so long echo sessions and
  connection churn keep RSS flat.
- **Per-connection closures in `viper` and `src/plugin/ws`.** Callbacks use plain functions and
  `Handler.data`; attach queues post one persistent wake closure, and `viper` recycles connection
  parsers while detached connections keep a separate `ViperConn` view. `Ws` releases its buffers,
  request snapshot strings and itself after `on_close`.
- **`viper` worker state under `-prealloc`.** The worker's connection map, free list, incoming
  queue and pooled `LoopConn` objects live on the ordinary heap, and `HubOpts.on_conn_close` lets
  `viper` release a detached connection handle after the hub closes its descriptor. The heap-scope
  helpers are shared in `vix.internal.heap`.
- **`ScratchPool.lease` returns no slot when no scratch key is registered**, instead of a nil
  pointer.

## [0.2.0] - 2026-12-16

### Added

- **The framework's own HTTP/1.1 server `vix.viper`.** A hand-written request parser with a
  vector head scan, one event loop per worker, keep-alive and pipelining, chunked and file
  bodies (`sendfile` and ranges), streaming and takeover, limits, timeouts, graceful shutdown,
  and a `-prealloc` request arena. A connection starts with a 4 KiB read buffer and grows its
  output with the answers; `viper.new(opts)` implements `vix.Server` and is launched with
  `app.run(viper.new(opts))`.
- **`vix.jsondoc`, the dynamic JSON document module.** `parse` owns every string and number,
  `Doc.root` and `Value` read and edit the document, and `Doc.encode` writes it back. It is an
  optional submodule: the root does not import it.
- **`vix.middleware.gzip`.** Compresses an eligible in-memory response when `Accept-Encoding`
  allows gzip, honours q-values and the `x-gzip` alias, sets `Content-Encoding: gzip` and adds
  `Vary: Accept-Encoding`; it leaves small, binary, file, stream and already-encoded bodies
  alone.
- **`vix.html_escape`.** Escapes `&`, `<`, `>`, `"` and `'` in one scan for HTML responses and
  error pages.
- **In-memory response bodies can use a reusable byte buffer.** `Response.json` now encodes with
  `json2.encode_append` into the response buffer, and `Response.bytes` / `Response.html_bytes`
  let a handler write a body through `BytesProducer` without an intermediate string. `Body`
  gains the `Bytes` variant; `snapshot` materializes it as `Text`, and gzip, logger and the
  static mount handle both variants. `kit.Worker` seeds/stores the buffer and clears it under
  `-prealloc`; `Response` grows from 128 to 176 B and `Ctx` from 400 to 448 B.
- **The transport writes `Date`.** `viper` and `fast` emit one IMF-fixdate `Date` header per
  response from a per-worker cache refreshed at most once per second, and a handler's own `Date`
  is ignored as a transport header; `HeaderName.date` spells it for the enum API. `kit.write_response_dated` carries the line for adapters;
  `kit.write_response` remains the undated form.
- **`Request.client_ip()` and `Options.trusted_proxy`.** The accessor answers the address of the
  client, and the option names the networks a request may arrive through as CIDRs
  (`['10.0.0.0/8', '::1/128']`). A peer outside the list is the client and its forwarding headers
  are ignored; a peer inside it has its `X-Forwarded-For` chain walked from the right. A malformed
  CIDR fails `run`. The adapter fills `RawRequest.remote_addr` only when the list is set, so a
  deployment without a proxy pays neither the syscall nor the bytes.
- **`Client.peer`** on the in-process test client, so a trusted-proxy handler is tested without a
  socket.
- **The log line carries the client address.** `LogEntry.client_ip` is what `Request.client_ip`
  answers — the peer, or the client a trusted proxy forwarded — the text sink writes it as
  `ip=…`, and `log_json` adds a `client_ip` key that is always present. It is empty when the
  adapter recorded no peer, which is what an adapter does when the lookup would cost a syscall
  per request.
- **`App.request_stop()`.** A handler starts a graceful shutdown on a goroutine of its own and
  returns immediately; `App.stop()` waits for in-flight requests and must be called from outside
  the request it drains.

### Changed

- **`viper` is a `vix.Server`, not a separate entry point.** `viper.new(opts)` is passed to
  `app.run`, the same contract as `app.run(fast.new())`; `viper.serve` is removed.
- **`Limits.request_timeout` is opt-in.** A zero means no deadline; the deadline feeds
  `remaining()` and replaces a late response with a 504, while the panic frame moves into
  `serve_into` (one defer per request instead of a middleware layer).
- **`App.run` waits for a shutdown started elsewhere.** A `stop` from another goroutine is
  waited for within `shutdown_timeout` before `run` returns, so in-flight requests and
  detached connections drain instead of racing process exit.
- **An event stream tells the proxy not to buffer it.** `Response.sse` and `rt.sse_head` write
  `X-Accel-Buffering: no`, which nginx honours and every other proxy ignores; a caller that
  supplies the header itself is refused instead of writing a duplicate.
- **The signal watcher blocks instead of polling.** `App.run` creates a pipe, the
  termination handler raises an atomic flag and writes one byte into it, and the watcher
  blocks on the read end, so a shutdown starts immediately and an idle process wakes no
  timer.
- **Static files are a route plugin.** `vix.middleware.staticfiles` is now
  `vix.plugin.assets`: `assets.mount` registers `GET` and `HEAD` on `prefix/{*path}` and
  lets the router own the matching, while `assets.handler(prefix, opts, fallback)` is the
  primitive a single-page application uses to serve its index for an unknown path. The
  pre-router `serve` middleware and `StaticOpts.prefix` are removed; `assets.serve_file`
  is unchanged. `StaticOpts.scan` is a `ScanMode`: `auto` indexes a `mount` and keeps a
  `handler` live, while `on` and `off` are explicit.
- **`Request.form_value` and `form_int`.** The single-field fast path scans a buffered
  urlencoded body in place and copies only the matched value; `FormValue` keeps an absent
  field (`none`) apart from an empty one (`some('')`). `form()` stays the bulk accessor.
- **Typed accessors answer a client typo with a 400.** `query_int`, `param_int`,
  `param_i64` and `form_int` return an `HttpError` (`invalid_query`, `invalid_path`,
  `invalid_form`) instead of a plain error that rendered as a 500.

### Fixed

- **A detached request allocates on the ordinary heap.** `Ctx.detach` opens a heap scope and
  `App.finish` closes it before the transport frees the request arena; the panic path closes
  it before rendering the error. A websocket handshake and an SSE stream copy the values they
  built before the detach, and a closure queued on the hub after the detach survives the
  request.
- **`viper` framing and limits.** A transfer coding other than `chunked` is refused, repeated
  `Connection` headers are combined with `close` winning, the read buffer grows to the ceiling
  without over-allocating, and the request line is included in the header ceiling.
- **`fast` body and takeover handling.** A chunk larger than the remaining body is rejected
  instead of copying past the end, and a streamed or ranged takeover lets the reactor close
  the descriptor instead of closing it twice.
- **`header_count_upto` no longer counts `0x8a` as a newline.**
- **Session revocation keys on the decoded signature**, so a non-canonical base64url spelling of
  a retired signature cannot bypass the revocation check.
- **`Response.bytes()` defaults `Content-Type` to `application/octet-stream`** on the wire, and
  `HEAD` detection is case-insensitive like method routing.
- **Wildcard routes stop at a double slash** instead of spanning an empty segment.
- **A 405 for an unknown method includes `Allow`.**
- **`scratch` calls `reset()` on the first use of a newly created slot.**

## [0.1.0] - 2026-12-12

The first release. `README.md` is the guide to what it does and what it does not;
`SPECIFICATION.md` holds the decisions behind it and the numbers that measured them.

### Added

- **The core.** Routing over a segment trie with groups, pipelines, typed route names and a
  read-only route table; a middleware chain composed once at registration; `Ctx` with `req`
  and `resp` halves, borrowing the adapter's request behind copying accessors; typed errors
  with one renderer and one recover frame; limits, graceful shutdown and panic hooks.
- **The request body.** Forms in both encodings, multipart with a spill to disk, a typed
  JSON decode, and a streaming source so a chunked body drives the same handler.
- **`vix.adapter.fast`, the `fasthttp` transport.** Sendfile and chunked bodies, SSE,
  connection takeover, keep-alive, and an opt-in `-prealloc` arena that refuses the backend
  it would leak on.
- **Eight middleware packages.** `staticfiles`, `logger`, `request_id`, `cors`, `timeout`,
  `session`, `csrf`, `auth`.
- **Long-lived connections.** `vix.rt` for a detached connection, `vix.hub` as the event loop,
  and `vix.plugin.ws` and `vix.plugin.sse` as the protocols on it.
- **`vix.pool`.** Blocking work off the request path, with a bounded queue the application
  owns and closes.
- **`vix.test`.** An in-process client over the real application, with a cookie jar, a memory
  connection and a streamed body.
- **Support packages.** `vix.url`, `vix.uuidv7` and `vix.adapter.kit`, the half a second
  transport reuses.
- **Twelve examples, a benchmark suite, and the `make.vsh` gate** that checks the tree, the
  docs and the tests.
