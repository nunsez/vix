# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Changes are recorded under *Unreleased* and move under a version when it is released.

## [Unreleased]

### Added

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

### Changed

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
