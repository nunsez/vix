# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Pre-release changes are recorded under *Unreleased*; a release moves them under its version.
The first release is `0.1.0`.

## [Unreleased]

### Added

- **`Request.form()` parses both form encodings and caches the result.** `vix.Form` carries
  `fields []FormField` and `files []Part`; `value(name) ?string`, `has(name)` and
  `file(name) ?Part` are the accessors. A urlencoded body is percent-decoded (`+` is a space),
  a multipart body reuses `Request.multipart()`, and a file part stays a `Part` so `save` and
  `bytes` work. A body of another type with bytes is `400 invalid_form`; a request with no body
  is an empty form. The body is read once, like `body_str`/`multipart`, and a second `form()`
  call returns the cache.
- **The test client can keep cookies between requests.** `test.Client.cookie_jar(true)` stores
  `Set-Cookie` under the browser's path rules, `clear_cookies()` drops the jar and the
  one-request cookies, and `test.TestResponse.cookies() []test.Cookie` parses every
  `Set-Cookie` value with its `Path`, `Domain`, `Max-Age`, `Expires`, `Secure`, `HttpOnly` and
  `SameSite` attributes. The jar is off by default; an explicit `cookie()` wins for one
  request.
- **Server-sent events have an encoder.** `vix.SSEEvent{id, event, data, retry}` and
  `vix.SSESender` (`vix.sse_sender(mut w)`, `send(event)`, `comment(text)`) write the
  event-stream format from a buffer that is reused per event, so a stream allocates nothing
  after its first event. `c.resp.sse_events` hands a handler the sender, so the framing is not
  something a handler can get wrong; `c.resp.sse` stays for a producer that writes the bytes
  itself. A multi-line payload becomes one `data:` line per line, and `\r`, `\n` and NUL are
  removed from `id` and `event`, so a user-supplied value cannot inject a field. `retry` is
  optional — `0` means "reconnect at once" — and a negative value is an error. `comment`
  writes the keep-alive line a proxy needs.
- **A request body can be a stream.** `RawRequest.source` is a `BodySource` — `Buffered` or
  `Streaming` — so a transport that delivers the body in chunks drives the same handler as
  one that buffers it. `Request.body_reader()` returns the body as an `io.Reader`, and
  `vix.test` gained `stream_body(chunk)` to exercise that path without a socket. The body
  limit is enforced while a stream is read, so a chunked body that announces no length is
  capped too.

### Changed

- **`-prealloc` is refused on the kqueue backend instead of leaking.** `vlib/fasthttp` hands the
  append handler a fresh output buffer per request and opens no request scope for it, so a
  macOS `-prealloc` build grew the process by 9.24 KB per request for a 2-byte response and by
  28.88 KB for a 4 KB one. `fast.run` now returns an error on macOS/BSD under `-prealloc`; the
  default build is unchanged and reports 0 KB of growth. The adapter's `-prealloc` tests are
  Linux-only (`adapter/fast/prealloc_linux_test.v`), and the arena primitives stay tested on
  every platform by `adapter/kit/arena_test.v`.
- **A group registers its own root with `g.get('', h)`.** The empty target is the mount point
  itself; `g.get('/', h)` keeps the trailing slash and registers `prefix + '/'`, and the
  top-level `r.get('', h)` stays an error. The rule is in `Router.register`, so every verb and
  `handle` follows it.
- **`Response.file()` sets the guessed MIME type at build time.** A snapshot and the in-process
  test client now see the same `Content-Type` the adapter writes; an explicit `Content-Type`
  header still wins, and an unknown extension is `application/octet-stream`.
- **The parsed-form pointer grows `Request` by 8 B.** `sizeof(Request)` is 264 B and
  `sizeof(Ctx)` 392 B. Under the default Boehm GC both layouts fit the same 512 B block, so the
  per-request allocation does not change; a `-prealloc` build pays the arena alignment.
- **`Request.set` and `Response.text` state their contracts.** `set` says a value must outlive
  the request and that `&T{}` is heap-allocated, while a pointer to a stack local dangles;
  `text` says its content type is the builder default and an explicit `Content-Type` header
  wins.
- **`Request.body_str()` returns `!string`, and `Request.raw_body()` is removed.** The body
  is read once: a second read is a `500 body_consumed` instead of an empty body. A body over
  `max_body_size` is the usual `413`, whether it was buffered or streamed. A handler that
  wants the bytes without a copy uses `body_reader()` with `io.read_all`.
- **`vix.StreamWriter` is removed; a stream producer writes into `io.Writer`.** A producer is
  now `fn (mut w io.Writer) !`, so `io.cp` and `io.MultiWriter` compose with it.
- **`StaticOpts.gzip` is `StaticOpts.encoders`.** A mount takes a list of `Encoder{name,
  encode}` instead of one bool, answers with the coding the request rates highest, and falls
  back to the next one in the list. The middleware imports no codec: gzip, zstd and brotli are
  all supplied by the caller, so a mount that never compresses links none of them. Compression
  is still off by default.

- **Each middleware is its own package under `middleware/`.** `import vix.middleware` is gone:
  a caller imports `vix.middleware.logger` and calls `logger.new(...)`, or imports
  `vix.middleware.staticfiles` and calls `staticfiles.serve(...)`. The static package is not
  named `static` because that is a V keyword, and a factory no longer repeats its package name.
  A program that installs only the logger is 20 496 B smaller than it was with the single
  package, because the compiler no longer sees the static middleware's dependencies.

- **`Plug` is `Middleware`.** `pub type Middleware = fn (h Handler) Handler`; `Router.use`,
  `Group.use`, `Router.pipeline`, `compose` and `before` take it, `RouteOpts.middleware` is the
  per-route chain, and `plug.v` is `chain.v`.
- **`worker_state` is `scratch`.** `App.scratch[T](opts ScratchOpts)` returns a `ScratchKey` the
  middleware captures and `c.scratch[T](key)` reads; `WorkerKey`, `WorkerSlot` and `WorkerPool` are
  `ScratchKey`, `ScratchSlot` and `ScratchPool`, and `worker.v` is `scratch.v`. `worker` now means only
  the server thread (`Options.workers`, `adapter.fast.Worker`), which it did not before: the scratch is
  leased per request, never per thread.
- **The response lives in `Ctx`.** A handler is `fn (mut c Ctx) !` and fills the response
  through `c.resp.status`, `c.resp.text`/`c.resp.json`/`c.resp.html`, `c.resp.file`,
  `c.resp.stream` and the header methods; it returns an error instead of a value. `Reply` remains
  only as the snapshot `c.resp.snapshot()` returns to the in-process test client.
- **`Ctx` is two named halves: `req` and `resp`.** `c.req` carries the borrowed request data,
  the path/query parameters, the materialized headers, the request state and the deadline;
  `c.resp` carries the status, the content type, the body and the raw response header block.
  Every accessor moved to its half (`c.req.query`, `c.req.header`, `c.resp.text`,
  `c.resp.append_header`), while `reset`, `app`, `scratch`, `path_for` and `url_for` stay on
  `Ctx`. `sizeof(Ctx)` is 376 B: `Request` 256 B and `Response` 120 B, with no padding between
  the halves.
- **The response snapshot is `Reply`, and `Response` is the live response.**
  `App.serve`, `c.resp.snapshot()` and `test.TestResponse` use `Reply{status, content_type, body}`;
  the fields are ordered so a literal reads positionally (`Reply{201, 'text/plain; charset=utf-8',
  body}`). `sizeof(Reply)` stays 64 B and `sizeof(Ctx)` 376 B.
- **The response header API is enum-first.** `c.resp.append_header`, `c.resp.set_header` and
  `c.resp.delete_header` take a `HeaderName`; the `_custom` forms take an arbitrary name.
  `c.resp.header`, `c.resp.header_custom` and `c.resp.header_values` read the response back, and
  `c.req.header` stays the request read.
- **The enum form of the response header API is the recommended one.** `append_header(.etag, value)`
  compares the name by value; the `_custom` form folds it case-insensitively four times and costs
  about a fifth more per header.
- **The test client mirrors the naming.** `Client.header(.content_type, value)` and
  `Client.header_custom(name, value)`; `TestResponse` gains `header_values`, `has_header` and
  `stream()`.
- **`scratch` is keyed per middleware and resets itself.** `App.scratch[T](factory: ...)` returns a
  `ScratchKey` the middleware captures, and `c.scratch[T](key)` reads that middleware's slot; the first
  access in each request calls `T.reset()`, so a handler cannot see another request's scratch and
  cannot forget to clear it. The factory returns `vix.Resettable`, so `T` must define
  `fn (mut t T) reset()`. The factory is optional: without it a zero `&T{}` is
  created. There is no `_cached` variant: a cache shared across requests belongs
  in the `App` struct or the adapter's per-worker scratch.

- **The header-count limit is enforced with a bounded scan.** A block too small to break the limit is
  not counted, and a larger one stops counting at the limit instead of reading to the end.
- **The error handler is the renderer.** `App.error_handler` is called with a clean response whose
  status is already the error's status, so nothing the failed handler wrote survives and a hook
  that writes only a body still answers with the right code. `Ctx.render_error(err)` is the
  built-in renderer, for a hook that keeps the standard negotiated body and adds to it; a header
  on every response is still `on_status`'s job, and a header that belongs to the answer rather
  than to the handler is `Response.commit`'s.

- **Registration is refused once `run` takes the adapter.** `App.use`, `routes`, `configure`,
  `error_handler`, `on_status`, `on_panic` and `scratch` panic instead of mutating data the
  request path reads without a lock.

- **Global middleware wraps the whole dispatch.** `app.use(mw)` composes one chain around the
  dispatcher, so a middleware sees a 404, a 405, the automatic `OPTIONS`, a limit rejection and a
  shutdown 503, not only a matched route. The deadline, the concurrency slot and the scratch
  lease are set up before the user middleware, so `c.req.remaining()` and `c.scratch[T]()` work
  there; the concurrency-busy 503 is the one response that does not enter the chain.

### Removed

- **`Router.use`.** Global middleware is registered with `App.use`; a `Router` alone has no
  dispatcher, so `use` on it was a no-op. `App.routes` no longer composes the chain, because the
  chain does not depend on the routes.

- `Options.reuse_ctx` and `VIX_REUSE_CTX`. The adapter no longer keeps one `Ctx` per worker: a
  fresh context is a stack value, and the knob measured no difference.

### Added

- **`Method.unknown`.** A wire method the router cannot register maps to it instead of a 405
  before the chain, so a global middleware sees the request; `register` rejects it.

- **`HttpError.allow` and `FailOpts.allow`.** A 405 carries its `Allow` value on the error and
  the renderer writes it after trimming the response, so the header survives without committing
  the block.

- **`App.on_panic`.** A hook that reports a panic the core frame recovered, with the message and
  the request, before the 500 is rendered.

- **`on_status` may be called more than once.** The hooks run in registration order.

- **`vix.middleware.request_id`.** `request_id.new(header: 'X-Request-Id', force: false)` gives
  every request an id, reuses the one a proxy sent when it is 1–128 printable ASCII bytes and
  replaces anything else, and advertises the result in the response header. The id is written
  before `next`, so a handler reads it through `c.resp.header_custom(header)` and the logger
  reports it, and it survives the error renderer. Installed with `app.use`, it covers a 404 too.

- **`vix.uuidv7`.** `uuidv7.new()!` returns a `Generator` and `next()` returns an RFC 9562
  UUIDv7 string: 48 bits of milliseconds, the version and variant bits, and 74 bits that start
  at a `crypto.rand` seed and increment per id, so ids sort by time, never repeat, and never
  follow a clock step backwards. A generator is safe to share between threads.

- **`Response.commit` and `Response.keep_header`.** A header written through `keep_header`, or
  anything written before `commit`, survives `Ctx.render_error` and `App.error_handler`; the
  renderer still drops everything a failed handler wrote.

- **`vix.middleware.staticfiles` serves pre-compressed files.** `serve(root: ...,
  precompressed: [Precompressed{'zstd', '.zst'}, Precompressed{'gzip', '.gz'}])` answers a
  request for `app.css` from `app.css.zst` when that file exists and the client accepts the
  coding, with the media type of the original and the body still a `File`. Nothing is read
  and nothing is encoded, so a coded hit costs one `lstat`, or none with `scan`.

- **`vix.middleware.staticfiles.Encoder`.** An `Encoder` is one HTTP content coding: the name
  the answer carries and the function that produces the body, so `Encoder{'gzip', gzip.compress}`
  is the whole gzip coding and zstd is a closure over `zstd.compress`. The middleware imports no
  codec, which makes an uncompressed mount 38 368 B smaller.
- **`vix.middleware.staticfiles.serve` can skip hidden names.** `serve(root: ..., skip_hidden: true)`
  refuses a path segment that starts with a dot in both lookup modes, so a `.env` or a `.git`
  under the root is neither served nor indexed. A name without an extension is still served.
  Off by default, because `/.well-known/` is served from a static tree.

- **`vix.middleware.staticfiles.serve` can index the root once.** `serve(root: ..., scan: true)`
  walks the directory at registration and serves from a URL-to-file map, so a request costs one
  lookup instead of a `stat` and a `real_path`: 671 ns against 5205 ns for the same request. The
  index is a snapshot, so a file added after registration is not served and a replaced file keeps
  the validators it had at startup.

- **`vix.middleware.staticfiles.serve_file` serves one named file with the cache layer of a
  mount.** `serve_file(mut c, path, max_age: ...)` writes `ETag`, `Last-Modified` and an optional
  `Cache-Control` and answers a matching `If-None-Match` or `If-Modified-Since` with a `304`, so a
  single file does not need a mount over its directory. The body stays a `File`, so sendfile,
  `Range`, `If-Range` and `HEAD` are unchanged; the path is the program's, not the request's.

- **`vix.middleware.logger` reports every request through a sink.** `new(out: ..., sink: ...,
  request_id_header: ...)` returns a middleware that passes one `LogEntry` — method, path, matched route
  pattern, status, duration and request id — and the `out` stream to a `LogSink` function after the chain
  finishes. `out` defaults to stderr, the default sink writes one text line and `log_json` writes one JSON
  object; the id is read from the response header first and the request header second, so an id a
  middleware or a handler advertised is the id in the log, and an entry also carries the body length and
  the error message the chain returned. A request that never matches a route is not logged; a request
  whose handler panicked is logged as a 500 with the panic message and still renders the framework's
  500. `App.on_status` sees every response.
- **`vix.mime_for` maps a file extension to a media type.** The adapter and the static middleware
  share one table instead of two identical copies, so a file cannot be typed differently depending on
  whether a handler named it or a mount served it.
- **`vix.url` holds the pure URL primitives.** `hex_val`, `percent_decode_path` and
  `append_url_encoded` are shared by the core, the adapter and the middleware, so a hexadecimal digit
  and a path decoder have one implementation; the scanners that read borrowed adapter bytes stay
  private in `vix`.
- **`vix.middleware.staticfiles.serve` serves a directory as files.** `serve(root: ..., prefix: ...,
  index: ..., max_age: ..., gzip: ...)` answers `GET` and `HEAD` with the media type, `ETag`,
  `Last-Modified`, `Cache-Control`, a conditional `304` and an opt-in gzip body, refuses a path that
  leaves the root, and falls through for everything else, so a mount needs a catch-all route. A byte
  range is answered by the adapter, which now honours `If-Range`.
- `benchmarks/compare/` — a cross-framework comparison (vix GC/prealloc, veb GC/prealloc,
  Go `net/http`, Go `fasthttp`) with a pipelining load generator and a Linux runner.
