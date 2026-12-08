# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Pre-release changes are recorded under *Unreleased*; a release moves them under its version.
The first release is `0.1.0`.

## [Unreleased]

### Changed

- **The response lives in `Ctx`.** A handler is `fn (mut c Ctx) !` and fills the response
  through `c.status`, `c.text`/`c.json`/`c.html`, `c.file`, `c.stream` and the header methods;
  it returns an error instead of a value. `Reply` remains only as the snapshot
  `App.serve` returns to the in-process test client.
- **The response snapshot is `Reply`, and `Response` is free for the live response.**
  `App.serve`, `Ctx.snapshot()` and `test.TestResponse` use `Reply{status, content_type, body}`;
  the fields are ordered so a literal reads positionally (`Reply{201, 'text/plain; charset=utf-8',
  body}`). `sizeof(Reply)` stays 64 B and `sizeof(Ctx)` 376 B.
- **The response header API is enum-first.** `append_header`, `set_header` and `delete_header`
  take a `HeaderName`; the `_custom` forms take an arbitrary name. `resp_header`,
  `resp_header_custom` and `resp_header_values` read the response back. `Ctx.header` stays the
  request read.
- **The enum form of the response header API is the recommended one.** `append_header(.etag, value)`
  compares the name by value; the `_custom` form folds it case-insensitively four times and costs
  about a fifth more per header.
- **The test client mirrors the naming.** `Client.header(.content_type, value)` and
  `Client.header_custom(name, value)`; `TestResponse` gains `header_values`, `has_header` and
  `stream()`.

- **The header-count limit is enforced with a bounded scan.** A block too small to break the limit is
  not counted, and a larger one stops counting at the limit instead of reading to the end.
- **The error handler is the renderer.** `App.error_handler` is called with a clean response whose
  status is already the error's status, so nothing the failed handler wrote survives and a hook
  that writes only a body still answers with the right code. `Ctx.render_error(err)` is the
  built-in renderer, for a hook that keeps the standard negotiated body and adds to it; a header
  on every response is still `on_status`'s job.

### Removed

- `Options.reuse_ctx` and `VIX_REUSE_CTX`. The adapter no longer keeps one `Ctx` per worker: a
  fresh context is a stack value, and the knob measured no difference.

### Added

- `benchmarks/compare/` — a cross-framework comparison (vix GC/prealloc, veb GC/prealloc,
  Go `net/http`, Go `fasthttp`) with a pipelining load generator and a Linux runner.
