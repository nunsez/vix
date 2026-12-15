# vix — Design Specification

Status: **0.1.0** · Created: 2026-06-06 · Updated: 2026-12-15

Single source of truth for vix: one row per decision (`D*`) and per measured fact (`E*`).
Nothing may contradict a row here. A new fact or decision is a new row; an old one is marked
`*(superseded by DNN)*` and never rewritten. The full argument behind a row lives in the commit
that added it — this file keeps the decision, the number and the command that reproduces it.

---

## 1. Environment facts

| Fact | Value |
| --- | --- |
| Language | V 0.5.3 |
| Layout | sources at the repository root (`module vix`), subdirectories are submodules, `vix/alias.v` pins the import path (D9, D75, E78, E103) |
| Dependencies | none: `v.mod dependencies: []` |
| Gate | `v make.vsh check` plus the example build (see `CONTRIBUTING.md`) |

### 1.1 Stdlib facts that hold decisions

- `net.http` has no streaming, no takeover and no sendfile; TLS and HTTP/2 live only there (E22).
- `fasthttp` has append handlers, `takeover`, `file_path` and per-worker state; no TLS, no
  HTTP/2 (E23).
- The `json` module is gone in 0.5.3; `json2` is the only JSON API (E14).
- `net.websocket` pulls `net.http`: +43 s of `-prod` build and +275 KB of binary (E166).
- `string.int()` is silently lossy; `strconv.parse_int` is the only parser (E11).
- `vlib/mime/multipart` copies every part, returns no error and has no limit (D127).
- The prealloc arena API is `vlib/builtin/prealloc.c.v`, compiled into every build (E84).

### 1.2 Measured facts

`Command` is the shortest reproduction; `throwaway` is a scratch module outside the repository.

| ID | Fact | Command |
| --- | --- | --- |
| E1 | Typed extractors are feasible: `$for f in T.fields` + `$if f.typ is int` builds a handler wrapper. | throwaway |
| E2 | A generic anon fn inside a generic fn is written `fn [captures] [T](...)`, not `fn [T, captures](...)`. | throwaway |
| E3 | `$for` + `$if f.typ` covers flat scalars only; nested structs, optionals and aliases need extra branches. | throwaway |
| E4 | A bound method value with a `mut` receiver cannot escape its call site. | throwaway |
| E5 | A `&self` method value escapes only if the receiver type is `@[heap]`. | throwaway |
| E6 | Mutable controller state is reachable through a closure capturing `[mut ctr]`. | throwaway |
| E7 | Closure-capturing middleware composes: `fn mw(next fn (Ctx) string) fn (Ctx) string`. | throwaway |
| E8 | `@[params]` structs give named arguments. | throwaway |
| E9 | `import vix.mw` resolves `mw/` next to `v.mod`. | throwaway |
| E10 | V has no function overloading. | — |
| E11 | `string.int()` is silently lossy: `'abc'`→0, `'12abc'`→12, overflow clamps to `2147483647`. | throwaway |
| E12 | A generic accessor over `map[string]voidptr` works; `unsafe` stays on one line. | throwaway |
| E13 | Middleware chain, `-prod`, 3 layers: tower 7–16 ns, onion 11–12, manual param 14, typed extractor 19–23. | throwaway |
| E14 | The `json` module is removed in 0.5.3; use `json2.decode[T]` / `json2.encode`. | — |
| E15 | Custom field types in a comptime extractor emit a garbage int literal or invalid C. | throwaway |
| E16 | `$if f.typ is ?int` and `$option` work; struct field defaults are not introspectable. | throwaway |
| E17 | A custom error is a struct with `msg()`/`code()`; `err is MyError` smartcasts. | throwaway |
| E18 | In-process handler call 0.37 µs/req vs loopback HTTP 113.13 µs/req (~309x). | throwaway |
| E19 | *(measured without an arena; see E84)* `-prealloc` leaks ~1 KB/req for `&Ctx{}` + 2 maps; default GC stabilises at 4.7 MB. | throwaway |
| E20 | `net.http.Request.url` is the raw, percent-encoded request target. | — |
| E21 | Method reflection works; the `...args` spread converts strings to declared types silently. | throwaway |
| E22 | `net.http` has no streaming, takeover or sendfile; `Response.body` is a `string`. It does have TLS and HTTP/2. | — |
| E23 | `fasthttp` has no TLS and no HTTP/2; it has append handlers, `takeover`, `file_path`, per-worker state. | — |
| E24 | veb runs its own accept loop for HTTPS and documents "HTTPS connections do not support takeover" — no SSE over TLS. | vlib/veb |
| E25 | `$for param in F.params` works for a generic fn-type parameter; `$for param in h.params` emits nothing. | throwaway |
| E26 | The `...args` spread corrupts optionals: `?int` receives `Option(1)` for `'3'`, `Option(0)` for `''`. | throwaway |
| E27 | `http.Response.write_to(mut sb)` serializes into a caller buffer. | — |
| E28 | `type Handler = fn (mut c Ctx) !Response` composes with tower middleware; mutation propagates. | throwaway |
| E29 | Strict extraction, 3 params: manual 15 ns, args struct 50, inline params 65. | throwaway |
| E30 | Dependency access: `ctx.get[App]('app')` 7.8–8.5 ns, captured `app` 3.3–3.5 ns. | throwaway |
| E31 | *(unverified)* Streaming APIs: Phoenix `send_chunked`/`chunk`, Go `ResponseWriter`+`Flusher`, axum `Body::from_stream`, Roda `r.stream`, veb `ctx.takeover_conn()`. | — |
| E32 | Per-request allocation under `-prealloc`: `&Ctx{}` 357 B, + map 709 B, + state 1589 B, realistic 3125 B. | throwaway |
| E33 | Access cost: `voidptr` field 0 ns, state map lookup 8.7, `clear()`+set 25.5, map realloc 77.2. | throwaway |
| E34 | `x()!` inside a non-Result function is a compile error. | throwaway |
| E35 | Conn-in/conn-out 18.7 ns/op; a 32-byte response 0 ns. | throwaway |
| E36 | Attribute schemas work on struct fields and `A.methods`; standalone fn attributes are unreachable. | throwaway |
| E37 | Attributes are single-instance (a duplicate is a compile error); fields may be `string`, integer, `bool` or an enum. | throwaway |
| E38 | veb builds OpenAPI with a typed fluent builder, not attributes. | vlib/veb |
| E39 | A handler value carries no name and no attributes (`typeof(h).name` is the fn type). | throwaway |
| E40 | `net.http.Response` is 4896 B, 52.6 ns by value; `Header` is `[50]HeaderKV`. | throwaway |
| E41 | Stdlib `write_to` serializes a one-header response in 220 ns. | throwaway |
| E42 | `net.http.parse_request` costs ~2.0 µs/req (2.52 µs with a 4096-byte reader). | throwaway |
| E43 | `parse_request` allocates a cookies map and validates every header through `add_custom`. | vlib/net/http |
| E44 | A `map` field costs 32.8 ns per response, a `[]string` field 0 ns; `&Response` buys nothing (34.6 vs 33.1). | throwaway |
| E45 | `Body = Text \| File \| Stream` is 40 B with larger variants; the D63 shapes give 32 B (E83). | throwaway |
| E46 | A 224-byte `Ctx` allocates in 58.7 ns; the same `Ctx` embedding `http.Request` (2808 B) in 317.7. | throwaway |
| E47 | Enum→int needs a cast; `@[params] struct NamedOpts[T]` makes enum-typed registration work. | throwaway |
| E48 | `$for v in T.values` yields `EnumData{name, value, attrs, attributes}`; use `v.name`. | throwaway |
| E49 | Enum values carry typed attributes: `@[Path('/users/{id}')] user` is readable in `$for e in T.values`. | throwaway |
| E50 | Enum members may be ordinary words; V keywords need a suffix (`type_`). | throwaway |
| E51 | `$if T is string { } $else { }` inside a generic method works, so one `r.get` accepts a path and an enum. | throwaway |
| E52 | *(numbers superseded by E93)* Trie matching 113/100/100–104/118 ns at 10/100/1000/10 000 routes; a flat scan of 1000 patterns is 2340 ns. | throwaway |
| E53 | Router memory over a 2.1 MB baseline: 1000 routes +0.9 MB, 10 000 +6.3 MB, 50 000 +30 MB. | throwaway |
| E54 | 20 000 route registrations compile in 0.17 s; a 1000-member enum in 0.26 s, 5000 in 0.35 s. | throwaway |
| E55 | A comptime enum scan is O(n) per call: 32 ns @10 members, 490 @1000, 12.7 µs @5000. | throwaway |
| E56 | Closures must list their captures (`fn [users] ...`); without the list the compiler errors. | throwaway |
| E57 | Absolute enum paths double under a group prefix; relative ones mount correctly. | throwaway |
| E58 | *(corrected by E86)* A custom error must embed `Error` to be usable in `!T`; a field named `msg` collides with `msg()`. | throwaway |
| E59 | An Option cannot be propagated with `!`; `?`-propagation from a `!` handler is deprecated. | throwaway |
| E60 | An external module can `import vix` and export `pub fn x(opts) vix.Middleware`. | throwaway |
| E61 | A struct cannot be named `Error` anywhere (`cannot register struct 'Error'`). | throwaway |
| E62 | Stateful middleware needs a `@[heap]` struct, a `mut` receiver and a `fn [mut l]` capture. | throwaway |
| E63 | Named arguments require `@[params]` on the argument struct. | throwaway |
| E64 | A pre-composed 3-layer chain costs 12.9 ns/op; composed per request 780 ns (60x). | throwaway |
| E65 | With pre-composition a layer costs ~4.3 ns. | throwaway |
| E66 | 20 000 own functions compile in 0.73 s cold / 0.07 s cached; `-skip-unused` is obsolete. | throwaway |
| E67 | `import net.http` costs +0.8–1.0 s of build, `import fasthttp` +3.45 s cold. | throwaway |
| E68 | V cannot alias an alias; a `core`/`vix` split leaks `core.Ctx` into every signature. | throwaway |
| E69 | `$if prealloc` is a valid compile-time branch and is true under `-prealloc`. | throwaway |
| E70 | Typed state keys are not compile-checked: `set(Key[User]{}, &Post{})` compiles. | throwaway |
| E71 | `fn [a] [A] () {}` anchors a heap object against the GC inside a generic fn. | throwaway |
| E72 | Edge-list children: 4.7 vs 8.4 MB at 10 000 routes, but 734 vs ~100 ns at a 1000-way fanout. | throwaway |
| E73 | `gc_heap_usage()`, `gc_collect`, `gc_enable/disable`, `gc_check_leaks` exist. | — |
| E74 | `[]u8.bytestr()` copies; `buf.str()` returns `[104, 101, ...]`, not the text. | throwaway |
| E75 | An `expired` flag catches a retained `&Ctx` but not a retained `[]u8`, which changes silently. | throwaway |
| E76 | `&T{}` always heap-allocates; `@[heap]` is required only for an escaping bound method value. | throwaway |
| E77 | `bytestr()` costs 15.3 ns for 25 B, 14.8 for 120 B, 85.1 for 1 KB. | throwaway |
| E78 | Root `module vix` + `v.mod` resolves as `import vix`; `adapter/fast/` is `vix.adapter.fast`; `v test .` is recursive; `v build .` on a library root fails. | throwaway |
| E79 | `-prod` strips `assert` outside `_test.v` but keeps asserts in tests; `v vet -W` and `v check-md` exit non-zero on findings. | — |
| E80 | `sizeof([]u8)` is 48 B, `sizeof(string)` 24 B; a 7-slice `Ctx` is 400 B, with one `&RawRequest` 216 B. | throwaway |
| E81 | Accessors on a 42-byte query: `query()` hit 72–79 ns, miss 50, `query_string()` 9, `header()` 8.5, cached `path()` 1.2; materializing `[]ParamKV` 169–173, `parse_query` 642–654. | `VIX_BENCH=1 v -prod -stats test query_bench_test.v` |
| E82 | `typeof[T]().name` is module-qualified inside a generic fn (`vix.StateUser`) and not outside it. | `v test state_test.v` |
| E83 | `Text`/`File` 24 B, empty `Stream` 1 B (0 under `-prod`), `Body` 32 B, `Response` 88 B; a second `File` string makes `Response` 112 B. | `v test response_test.v` |
| E84 | `vlib/builtin/prealloc.c.v` exposes `prealloc_scope_begin/leave/reenter/end/abandon/free_after/checkpoint` in every build; `fasthttp` opens the arena only on the legacy path. | vlib/builtin |
| E85 | Under `-prealloc` `$if gcboehm` is still true while `gc_heap_usage().total_bytes` is 0. | throwaway |
| E86 | `IError` is `msg()` + `code() int`; a struct with both needs no embed and smartcasts in `or`. A field `code` coexists with `code() int`. | `v test error_test.v` |
| E87 | `struct S implements IError { }` is checked at the declaration. | throwaway |
| E88 | Interpolating an `IError` calls its own `str()` and appends `; code: N` when `code() > 0`. | throwaway |
| E89 | Accept negotiation: one lowercase + three scans costs 47–49 ns (browser header), 26 (json), 13 (`*/*`); three `accepts_media()` calls 74–84, 66–67, 102–106. | `VIX_BENCH=1 v -prod test error_bench_test.v` |
| E90 | `sizeof(Ctx)` 216 B, `sizeof(Response)` 88; `&Ctx{}` 50–51 ns; `reset()` 6 ns empty, 13–14 with 2 params + 1 state; `param()` hit 28–29 (superseded by E92), with `%20` 80–81, miss 11; `set`+`get` 15. | `v -prod run benchmarks/ctx.v` |
| E91 | Returning an `IError` from a `!T` function is an error return; the `or` branch sees `err is HttpError`. | throwaway |
| E92 | `param()` after the rewrite: hit 13–14 ns, with one `%20` 25–27, miss 11. | `v -prod run benchmarks/ctx.v` |
| E93 | Matching a fixed 4-segment path: hit 55–59 ns, miss 16–18, flat from 10 to 10 000 routes; the `bytes()` variant 61–68. | `VIX_BENCH=1 v -prod -stats test router_bench_test.v` |
| E94 | A `mut` capture of a pointer variable captures the stack slot, so a closure outliving its frame reads dead memory; capture the pointer by value. A `mut` capture of a struct value is owned by the closure. | `v test group_test.v` |
| E95 | Middleware: no layer 0 ns, 3 layers pre-composed 9 ns (3.0 each), composed per request 899–907 (100x). | `v -prod run benchmarks/middleware.v` |
| E96 | `sizeof(Ctx)` 248 B, `sizeof(RawRequest)` 240 B after the route identity; `&Ctx{}` still 50–51 ns. | `v -prod run benchmarks/ctx.v` |
| E97 | Storing a `&RawRequest` parameter in `Ctx.raw` is rejected unless `RawRequest` is `@[heap]`. | throwaway |
| E98 | `extract_params` costs 46–48 ns for one param + wildcard, 41–42 for two, into a reused slice; the matcher is unchanged (54–55 hit, 16–17 miss). | `VIX_BENCH=1 v -prod -stats test extract_bench_test.v` |
| E99 | `?bool` is 2 bytes; `Options{reuse_ctx: false}` is `some(false)`, `Options{}` is `none`. `?true` is a syntax error. | throwaway |
| E100 | A module-level adapter registry needs `__global` and `-enable-globals`; an interface field cannot be `nil`; returning `&App` from a `mut` method needs `@[heap]` on `App`. | throwaway |
| E101 | Two equal 5000-request batches change the live heap by +667 then −465 KB (dev) and +774 then −365 KB (`-prod`); `total_bytes` grows 9.3 MB because it is cumulative. | `v test test/client_test.v` |
| E102 | A helper reachable only from a generic is reported `notice: unused function` in a build that never instantiates it; `@[markused]` silences it. | `v build` of a consumer |
| E103 | The tree builds from `/tmp/notvix` and a git worktree once `vix/alias.v` exists; without it the first submodule import fails. | `v make.vsh check` in a copy |
| E104 | The dispatcher limits cost 177–180 ns/req against 151 (+18–19%): two monotonic reads ~21 ns, two atomics ~8. `time.sys_mono_now()` 15–19 ns, `time.now().unix_nano()` 267–290. `Ctx` 256 B. | `v -prod run benchmarks/dispatch.v` |
| E105 | Defaults elsewhere: veb 64 MiB body / 64 KiB head / 50 headers / 30 s; fasthttp 4 MiB body / 256k connections; V `net.http` 8 MiB / 64 KiB / 50 / 30 s / 1024 slots; Go 1 MiB head, no body limit. | sources |
| E106 | `for b in raw` over `[]u8` is 10x slower than an index loop: 1043 vs 96 ns for 590 B; through `serve_into` 1224 vs 270 vs 184 ns with an adapter-supplied count. `RawRequest` 248 B. | `v -prod` |
| E107 | `recover()` returns only the message; a recover frame costs 28 ns and the request +6% (192 vs 181–182 ns). | `v -prod run benchmarks/dispatch.v` |
| E108 | `stdatomic.add_u64` returns the new value; `fetch_add_u64` returns the previous one. | throwaway |
| E109 | *(the `-race` sentence is superseded by E111)* A signal closure with captures works but must be kept alive in a field; `sync.Semaphore` is not async-signal-safe on macOS; `C.raise(15)` drives the path in a test. | `v test .` |
| E110 | Mapping a parsed `fasthttp` request into a reused `RawRequest` costs 26–30 ns/op; the adapter does not count header lines. | `VIX_BENCH=1 v -prod -stats test adapter/fast/map_bench_test.v` |
| E111 | `v -race test adapter/fast/fast_test.v` fails with four ThreadSanitizer warnings inside the BSD backend of `fasthttp` (`poll_fds`/`socket_fd` vs `stop_accepting`). CI does not run `-race`. | `v -race test adapter/fast/fast_test.v` |
| E112 | The serializer costs 43 ns/op; interpolated strings 87–88; stdlib `write_to` 220. No allocation on Linux, one `ensure_cap` on BSD. | `VIX_BENCH=1 v -prod -stats test adapter/fast/write_bench_test.v` |
| E113 | `sizeof(Stream)` 8 B, so `Body` 32 B and `Response` 88 B; the split writer stays at 43–44 ns. | `v test response_test.v` |
| E114 | Leasing a scratch slot costs 1–2 ns for an app that never calls `App.scratch` (192–193 vs 191 ns); `Ctx` stays 256 B by field reordering. | `v -prod run benchmarks/dispatch.v` |
| E115 | 10 000 keep-alive requests grow RSS by 0 KB in the second 5000 and 80 KB in the first; under `-prealloc` the gate is Linux-only (R10). | `v test adapter/fast/fast_test.v` |
| E116 | `fasthttp` frames a chunked request but does not decode it; the framer rejects a final coding that is not chunked. | vlib/fasthttp |
| E117 | `json2` segfaults under `-prealloc` when its first encode happens inside a request: the field-info cache is a lazily initialised function-static. Warming it at startup fixes it. Recorded as G10. | `-prealloc` soak |
| E118 | E2E over one keep-alive loopback connection: hello 75.7–77.1 µs/op, JSON 77.4–79.7, five middleware 77.5–79.2, one param 76.3–77.9. | `v -prod run benchmarks/e2e.v` |
| E119 | 60 s at 5000 req/s: p50 74 µs, p99 104 (second half 100); live heap 4.45 MB, min = max after warmup; RSS +1008 KB. `-prealloc`: p99 108, RSS growth is the BSD append path (E115). | `v -prod run benchmarks/soak.v -- --seconds 60` |
| E120 | With the response on the context: `sizeof(Ctx)` 376 B, `sizeof(Response)` 64 B, `&Ctx{}` 87 ns, `reset()` 6 ns; `ctx_test.v` pins 384. | `v -prod run benchmarks/ctx.v` |
| E121 | *(superseded by E175)* Cross-framework, Linux arm64, pipelined µs/req on `/` and `/plugs`: `vfast_bare` 0.226/0.227, `vix_gc` 0.340/0.508, `vix_prealloc` 0.589/0.707, `go_fasthttp` 0.313/0.494, `veb_prealloc` 1.573/1.957, `go_nethttp` 2.469/3.161, `veb_gc` 3.424/4.299. | `benchmarks/compare/run-linux.sh` |
| E122 | `append_header(.etag, ...)` costs 26 ns, `append_header_custom('X-Plug-1', ...)` 32 ns. | `v -prod run benchmarks/ctx.v` |
| E123 | The bounded header-count check moves `/` from 0.335 to 0.320 µs/req; `/plugs` unchanged. | `benchmarks/compare/run-linux.sh` |
| E124 | Four single-byte searches vs one byte loop: 1-byte value 11 vs 6 ns, 56-byte cookie 16 vs 37, 292-byte CSP 26 vs 148. | `v -prod run benchmarks/ctx.v` |
| E125 | `path_for` 129–140 ns/op with a prebuilt map, 251–289 with a map literal; `url_for` 274–311; hand concatenation 52–63. `Ctx` stays 376 B. | `v -prod run benchmarks/links.v` |
| E126 | `c.app[T]()` costs 1 ns; the 8-byte field changed meaning, `Ctx` stays 376 B. | `v -prod run benchmarks/ctx.v` |
| E127 | *(size half superseded by E143)* The snapshot is `Reply`, fields `status`, `content_type`, `body`; `sizeof(Reply)` 64 B. | `v test response_test.v` |
| E128 | *(size half superseded by E143)* `sizeof(Request)` 256 B + `sizeof(Response)` 120 B = `sizeof(Ctx)` 376 B; `&Ctx{}` 80–84 ns. | `v -prod run benchmarks/ctx.v` |
| E129 | A scratch key costs 20–22 ns/op: 169 ns without a key, 190 with one. | `v -prod run benchmarks/scratch.v` |
| E130 | An interface `reset()` costs 2.18 ns against 2.09 for `fn (voidptr)` (~0.09 ns). | throwaway |
| E131 | `sync.Mutex` vs `sync.RwMutex` write path: uncontended 20 vs 14 ns, 4 threads 27–39 vs 1367–1399. | throwaway |
| E132 | A `T{}` and a `&T{}` factory cost 8–14 ns each; `as &T` costs 1 ns. | throwaway |
| E133 | A ranged `File` costs +8 B in `Body`/`Response`/`Ctx` for an offset and +16 B for an offset and a length. | throwaway |
| E134 | *(superseded by E173)* Static guards: `static_compressible` 8–15 ns, `static_quality` 337 ns (browser value) / 84 (`gzip`), against `gzip.compress` 8.8 µs and a whole request 5.2 µs; the extension scan 26 vs 36 ns for `os.file_ext`. | `VIX_BENCH=1 v -prod -stats test middleware/staticfiles/static_bench_test.v` |
| E136 | Reading `st_mtimensec` through `C.stat` does not port: it fails a consumer build with `no member named 'st_mtimensec'`. Both forms cost 1295–1301 ns. | consumer build |
| E137 | A JSON log line 416 B / 299 ns, text 240 B / 86 ns, the rejected shape 2368 B / 479 ns; end to end +105 ns (+208 B) for text and +255 ns (+416 B) for JSON. | `VIX_BENCH=1 v -prod -stats test middleware/logger/logger_bench_test.v` |
| E138 | A recover frame costs 6 ns and 0 B: 151–155 ns without it, 158–159 with it. | same as E137 |
| E139 | Splitting `vix.middleware` into packages saves a logger-only program 20 496 B (542 432 vs 562 928). | `v -prod -o <bin> main.v` |
| E140 | *(superseded by E174)* The startup index serves a 760 B file in 671 ns against 5205 for a per-request lookup and 131 for no middleware; indexing costs 4473 ns and 700 B per file. | `VIX_BENCH=1 v -prod -stats test middleware/staticfiles/static_bench_test.v` |
| E141 | zstd encodes the 760 B asset in 1227 ns against gzip's 8762, but the whole request only drops 178 413 → 171 640 (4%). Importing `compress.zstd` adds 451 136 B; dropping the gzip import shrank a mount by 38 368 B. | same as E140 |
| E142 | A pre-compressed sidecar costs one `lstat`: 6528 vs 5148 ns without the index, 1115 vs 666 with it. Indexing 1000 files costs 2233 ns / 663 B each, 7246 / 704 with sidecars. | same as E140 |
| E143 | The commit mark costs 8 B: `sizeof(Response)` 128 B, `sizeof(Ctx)` 384 B, `Request` 256, `Reply` 64. | `v -prod run benchmarks/ctx.v` |
| E144 | A UUIDv7 costs 55 ns / 48 B; `request_id` adds ~95 ns / 144 B (156 → 250 ns). `time.utc().unix_milli()` 40 ns vs `time.now()` 271. | `VIX_BENCH=1 v -prod -stats test middleware/request_id/request_id_bench_test.v` |
| E145 | The global chain costs no measurable time: 200 ns/op against 192 before; three middleware layers stay at 9 ns. | `v -prod run benchmarks/dispatch.v` |
| E146 | A CORS grant costs 56 ns and no allocation; an echoed origin 109 ns / 32 B; a granted preflight 482.8 vs 177.0 for the automatic `OPTIONS`. | `VIX_BENCH=1 v -prod -stats test middleware/cors/cors_bench_test.v` |
| E147 | `BodySource` costs 16 B in `RawRequest` (264 B) and nothing in `Ctx`; a 1 KiB buffered body 107–117 ns, a streamed one 686–737 *(superseded by E148)*. | `VIX_BENCH=1 v -prod test query_bench_test.v` |
| E148 | A streamed body costs one copy: 64 KiB in 1629–2333 ns (one piece) or 2692–3428 (4 KiB pieces), against 1772–2427 buffered; chunked with no length 5991–7385; `io.read_all` 8337–9896; chunk-wise consumption 1593–1889. | same as E147 |
| E149 | The in-place `Accept-Encoding` scan costs 39 ns and 0 B for the browser value against 475 ns and 544 B split; a coded answer from the index drops 1115 → 871 ns. | `VIX_BENCH=1 v -prod -stats test plugin/assets/assets_bench_test.v` |
| E150 | A multipart body with a 64 KiB upload: parser 1.80–1.83 µs / 416 B, `Request.multipart()` 3.40–3.88 µs / 496 B; streamed 11.1–11.4 µs *(superseded by E152)*; the first version allocated 1072/1136 B. | `VIX_BENCH=1 v -prod -stats test multipart_bench_test.v` |
| E151 | The drain contract costs one word: `RawRequest` 272 B, `serve_into` 197–199 ns, `Ctx` unchanged. | `v -prod run benchmarks/dispatch.v` |
| E152 | A streamed multipart body is parsed without holding it: 11.7–12.6 µs / 206 KB for a 64 KiB upload in 4 KiB pieces (13% over the previous path); buffered 3.66–3.83 µs / 1008 B; a spilled file part 379–382 µs / 75.5 KB. `RawRequest` 320 B. | same as E150 |
| E153 | `Request.json` decodes a 96-byte object in 519–534 ns / 528 B against 622–638 / 624 for `json2.decode(c.req.body_str()!)`; streamed in 8 B pieces 716–735 / 800. | `VIX_BENCH=1 v -prod -stats test json_bench_test.v` |
| E154 | An event encoded into a reused buffer costs 60.6–60.9 ns / 0 B (one line) and 82.3–82.7 (four); `send` 63.3/86.7; a comment 11.0; `encode()` 95.8–97.7 / 320 B; vlib's encoder 155.1–158.1 / 608 B. Importing `net.http` adds 67 584 B. | `VIX_BENCH=1 v -prod -stats test sse_bench_test.v` |
| E155 | A route that reads nothing reports 0 B/op (was 48) and the dispatcher drops 197–198 → 178–185 ns/op; the param row 96 → 32 B/op. | `v -prod run benchmarks/dispatch.v` |
| E156 | A borrowed header lookup on a 20-header block: first 35.9–38.6 ns / 16 B, 16th 390–400 / 16, absent 440–453 / 0; a per-request split 753–760 / 640 and 3936 B to build the list. | `VIX_BENCH=1 v -prod -stats test query_bench_test.v` |
| E157 | A request that reads headers, carries two params and sets one state value allocates 544 B/op through a fresh `Ctx` and 144 B/op seeded; the three arrays are 400 B. | `v -prod run benchmarks/dispatch.v` |
| E158 | Handing the three arrays over is worth 45 ns/op: 508–511 without the seed, 463–464 with it. | `v -prod run benchmarks/dispatch.v` |
| E159 | The takeover mark costs 0 B: `Response` 128 B, `Ctx` 384, `Takeover` 4, `RawRequest` 336 B; dispatch unchanged at 178 ns. | `v -prod run benchmarks/ctx.v` |
| E160 | The takeover branch is inside the loopback noise: hello 79.3–80.2 vs 78.9–85.3 µs/op, json 80.0–83.7 vs 79.7–81.6, five middleware 81.2–85.1 vs 80.5–81.0, one param 79.8–80.2 vs 80.5–80.8. | `v -prod run benchmarks/e2e.v` |
| E161 | A detached connection costs one OS thread and ~36 KB RSS: 200 connections take the thread count 1 → 201 and RSS 3136 → 10 480 KB; `stop` closes them in 4–15 ms. | `v -prod run benchmarks/rt_soak.v` |
| E162 | An idle hub connection costs 8617 B at a 4096-byte buffer, 4515 at 2048/3072, 1032 at 512; the bookkeeping is ~1 KB. | `v -prod -o bin/hub_bench hub/hub_bench_test.v` |
| E163 | 10 000 subscribers and 10 000 peers: 20 000 events/s all delivered, publish p50 45 µs / p99 235 µs, loops at 42.9% and 23.5% of one core, RSS plateau after ~2.5 min, 5034 B per connection over both ends. | `v -prod run benchmarks/hub_soak.v -- --seconds 300` |
| E164 | Mapping the method in place saves 12 ns/req: 0.7165 → 0.7036 µs at one connection, 0.5376 → 0.5260 at 32 (+2.3%). | `benchmarks/compare` harness |
| E165 | A constant status line drops 0.5263 → 0.5079 µs at 32 connections (+3.6%); the framework's share of the path goes 0.5376 → 0.5079 (−5.5%) with E164. | same as E164 |
| E166 | Importing `net.websocket` for one frame decoder costs 43.15 s of `-prod` build and 308 240 B against 0.72 s and 33 424 B; `net.http` alone is 33.35 s and 270 928 B. | `v -prod -o /tmp/x build <file>.v` |
| E167 | A hub timer armed from a request thread did not fire while the loop waited (2.3 s late); after D144 the close arrives within 250 ms. | `v test plugin/ws` |
| E168 | A broadcast to 1000 SSE subscribers costs 6.2 µs p50 / 20.5 p99 to enqueue and 18.4 ms p50 / 23.3 p99 to the last byte, 18.4 µs per subscriber per event. | `v -prod run benchmarks/sse.v` |
| E169 | The parsed-form pointer costs 8 B in the context but no allocator bytes: `Request` 264 B, `Ctx` 392 B, `GC_size(&Ctx{})` 512 B for both layouts; dispatch 504 vs 503–505 ns. | `v -prod run benchmarks/ctx.v` |
| E170 | A cached `Request.form()` costs 8.6–8.8 ns / 0 B; parsing a 70 B urlencoded body and reading one field 719–724 ns / 2144 B. | `VIX_BENCH=1 form_bench_test.v` |
| E171 | A 50 ms job on the loop takes the turn p50 52 459 µs / p99 852 050 (6 ticks); idle 1148/1809; pooled (8 workers) 1152/2876. | `v -prod run benchmarks/pool_loop.v` |
| E172 | One field through `form_value` costs 267.1 ns / 1264 B against 528.8 / 2144 for `form()` and reading one field; a cached `form_value` costs 3.1 ns / 0 B against 4.0 / 0 for a cached `form()`. | `VIX_BENCH=1 v -prod -stats test form_bench_test.v` |
| E173 | Static guards under the route mount: `static_compressible` 3–16 ns, `static_quality` 53–58 ns (browser value) / 15–16 (`gzip`), against `gzip.compress` 8.8–9.2 µs and a whole mount request 5.28–5.4 µs. | `VIX_BENCH=1 v -prod -stats test plugin/assets/assets_bench_test.v` |
| E174 | The startup index serves a 760 B file in 767–771 ns against 5281–5285 for a per-request lookup and 144–149 for no mount; indexing costs 2284–2326 ns and 667–684 B per file. | `VIX_BENCH=1 v -prod -stats test plugin/assets/assets_bench_test.v` |
| E175 | *(superseded by E183)* Cross-framework rerun at `662f0ff`, Linux arm64, pipelined µs/req on `/` and `/plugs`: `vfast_bare` 0.224/0.228, `vix_gc` 0.332/0.506, `vix_prealloc` 0.526/0.660, `go_fasthttp` 0.312/0.497, `veb_prealloc` 1.525/1.653, `go_nethttp` 2.490/3.136, `veb_gc` 3.416/3.810; request/response `/` in req/s: `vfast_bare` 362 136, `vix_gc` 323 851, `go_fasthttp` 270 957. The `veb` rows moved 11–16% against E121 although `veb_app.v` changed only by a rename. | `benchmarks/compare/run-linux.sh` |
| E176 | The peer address costs 24 B of `RawRequest` — 336 → 360 B — and nothing in the hot path: `Ctx` 392 B, `Request` 264 B, `Response` 128 B unchanged. The adapter pays one `getpeername` per request and only when `Options.trusted_proxy` is set. | `v -prod run benchmarks/ctx.v` |
| E177 | The peer lookup through `net.peer_addr_from_socket_handle` costs 361 ns and the rendered literal 474 ns, against 340 ns for a whole request (E121); the same numbers hold under `-gc none`, so it is the call and not the collector. A per-request lookup therefore stays opt-in. | `v -prod run benchmarks/peer_addr.v` |
| E178 | The `viper` parser reads a 37 B request in 33 ns, a 457 B head with ten headers in 149 ns and a 557 B head with 21 headers in 202 ns, all-inclusive: the scan, the framing checks, the header block and the body view. `fasthttp.decode_http_request` on the same bytes takes 40, 505 and 744 ns, so the parser is 1.2x faster on the smallest request a client sends and 3.4x to 3.7x faster on the rest. The vector scan is the smaller half: 457 B of markers take 120 ns in C alone, and the state copy between V and C adds the rest. | `env VIX_BENCH=1 v -prod -stats test viper/parse_bench_test.v` |
| E181 | *(superseded by E182)* `viper` copies a 4 MiB `File` body into the socket at 648 MiB/s on macOS arm64 and 1039 MiB/s on Linux aarch64, measured through a loopback socket pair whose other end a thread drains, 20 rounds after a warm-up. The kernel primitive is not faster where it exists: `sendfile` on the same macOS host sends the same file at 541 MiB/s, 25% below the loop, so the portable path is also the faster one there. | `env VIX_BENCH=1 v -prod -stats test viper/file_bench_test.v` (macOS arm64, and the same in a Fedora 42 aarch64 container with `-gc none`) |
| E182 | `viper` sends a 4 MiB `File` body with the kernel's copy primitive at 7568 MiB/s on Linux aarch64 against 3550 MiB/s for the chunked read and write, 2.1x, measured through a loopback socket pair whose other end a thread drains with raw `recv`, 20 rounds after a warm-up. On macOS arm64 over the same loopback the primitive is 712 MiB/s against 647, and on a Unix socket pair, where the TCP stack is not the bottleneck, 1783 to 1863 against 834 to 1008. The first measurement of this pair (E181) was wrong: the reader polled before every read and the loopback hid the copy path. | `env VIX_BENCH=1 v -prod -stats test viper/file_bench_test.v` (macOS arm64; Linux aarch64 in a Fedora 42 container with `-gc none`) |
| E183 | Cross-framework rerun at `72a2982`, Linux arm64, pipelined µs/req on `/` and `/plugs`: `vfast_bare` 0.227/0.228, `viper_gc` 0.280/0.421, `go_fasthttp` 0.303/0.492, `vix_gc` 0.328/0.502, `viper_prealloc` 0.490/0.584, `vix_prealloc` 0.536/0.649, `veb_prealloc` 1.498/1.593, `veb_gc` 3.402/3.789; request/response `/` in req/s: `vfast_bare` 357 559, `viper_gc` 353 659, `vix_gc` 321 206, `go_fasthttp` 284 650. The own transport is the fastest framework row: the same application costs 15% less on `/` and 16% less on `/plugs` there than on the `fasthttp` adapter, so it is no regression on either route. The pipelined rows repeat within 0.4–3.7% of E175; the request/response tail does not — `veb_prealloc` p99 on `/plugs` went 3 198 → 1 487 µs. | `benchmarks/compare/run-linux.sh` |
| E184 | `App.serve_into` costs 76 ns/op with the deadline off, against 96 ns/op when every request took two `time.sys_mono_now()` readings and the panic frame was a chain middleware: 21% less, about 17 ns of it the two clock reads and 3 ns the removed middleware layer. The append-header length fast-path is neutral on this host (`append_header_custom` 29 ns before and after), while the Linux container priced the four case folds it removes at 14 ns (27 ns for the enum form, 41 for the custom one). | `v -prod run benchmarks/dispatch.v` and `v -prod run benchmarks/ctx.v` (macOS arm64); the Linux fold cost is the comparison run behind E183 |
| E185 | The response buffer of a `viper` connection starts empty and grows with the first answer: 2000 keep-alive connections that each served one 2-byte `baseline11` answer cost 4 768 B/conn against 20 873 B/conn when every connection was accepted with a 16 KiB buffer, a 4.4x drop with `read_buffer` at 1 KiB; at the 64 KiB default of the time (D188 lowers it) the same pair is 69 337 against 85 484 B/conn, exactly the 16 KiB removed. Throughput and CPU are unchanged (26 525 against 26 696 req/s over three 5 s runs, both bound by the host's loopback). | `viper/conn_test.v` for the contract; the resident set is a throwaway probe: 2000 sockets against `benchmarks/http_arena`, `ps -o rss=` before and after, macOS arm64 |
| E186 | The read buffer is 94% of what an idle `viper` connection costs, so its default is the transport's per-connection floor: 2000 keep-alive connections that each served one 2-byte `baseline11` answer cost 7 815 B/conn at a 4 KiB read buffer against 69 345 B/conn at the previous 64 KiB one, 8.9x, and the 1 KiB of E185 is still 4 768 B/conn. Throughput and CPU do not move (26 633 against 26 543 req/s over three 5 s runs, both bound by the host's loopback), and the 200 KiB body of `serve_test.v` still goes out through the growth path. The precedent is Go, not `fasthttp`: `net/http` reads through `bufio.NewReader` and its 4096-byte default (Go 1.27.4, `src/bufio/bufio.go:19`), while V's `fasthttp` port keeps `read_buf [buf_size]u8` with `buf_size = max_connection_size = 65536` inline in every connection struct (`vlib/fasthttp/fasthttp_bsd.c.v:158`, `fasthttp.v:11`). | `viper/conn_test.v` for the default; the resident set is the throwaway probe of E185, macOS arm64 |
| E187 | The connection a `viper` handler takes is a view, not a copy: 2000 keep-alive connections cost 7 569–7 586 B/conn against 7 840 with a per-connection `ViperConn` that held its own `net.TcpConn`, 285 B each (3.7%), which is the ceiling a connection with no `ViperConn` at all reaches (7 594). Throughput and CPU do not move (26 392–26 644 against 26 581–26 656 req/s over two 5 s runs each). | the resident set is the throwaway probe of E185, macOS arm64; `viper/ws_test.v` and `viper/serve_test.v` drive the taken connection |
| E188 | A closure's environment is allocated where the closure is created, so a closure created inside a `prealloc_scope` is freed with that scope and the next scope on the same thread reuses the memory: a closure created in one scope with a captured `111` returns `222`, the marker its successor captured, and the transport's per-request arena is the same scope. | `v -prealloc -gc none run` on a 20-line probe with two scopes in sequence, macOS arm64; the consequence is the `SIGBUS` of D190 |
| E189 | A websocket or an SSE stream that keeps anything the request arena owns reads freed memory after the next request on the same worker, and a test that upgrades, churns the worker with 64 KiB requests and then uses the connection fails: the websocket run dies with `SIGSEGV` inside the loop's close path (`Hub.finish` → `call_close` → the plugin's callback), the SSE run with `RUNTIME ERROR: invalid memory access` in `Stream.send`, because the stream's sink was overwritten. With the upgrade inside `prealloc_heap_begin`/`prealloc_heap_end` both files pass: 3 of 3, 4.3 s and 0.5 s of runtime. | `v -prealloc test plugin/ws/ plugin/sse/` on V 0.5.3 b75fac3, gcc 14.2.0, Linux amd64 in a container (correctness, not a performance number); the kqueue backend refuses `-prealloc`, so the defect only shows on Linux |
| E190 | The detach scope costs 1 ns on a request that does not detach: `serve_into` 73 ns against 72 with the mechanism removed, and the accessor rows 246 against 246 and 203 against 204, all `-prealloc -prod`, best of five rounds. A build without `-prealloc` compiles the scope and its call out and measures the same 76–77 ns as before the change. A first version put a `defer` of its own in `serve_into` and cost 4 ns on every `-prealloc` request; the call moved into `finish`, which is already deferred. | `v -prod run benchmarks/dispatch.v` and `v -prod -prealloc run benchmarks/dispatch.v`, macOS arm64, against the same file with the two lines removed |
| E191 | The detach scope costs 8 bytes of the context: `sizeof(Ctx)` is 400 B against 392, with `sizeof(Request)` 264 and `sizeof(Response)` 128 unchanged. The context is per worker and reused across requests, so the cost is per thread and not per connection or per request. | `conn_test.v` pins the size; `v -prod run benchmarks/ctx.v` reports it, macOS arm64 |
| E192 | *(numbers superseded by E193)* `vix.jsondoc` parses the 4096-body HttpArena corpus at 558.1 MB/s and parses, reorders and encodes at 304.3 MB/s, against 518.3 and 273.6 MB/s for the same code before it moved into the module; `Doc.encode` taking `&Doc` avoids copying the tape. `check.sh` passes 16/16 and `validate-json.py` passes 24/24 through the module. | `v -prod run benchmarks/jsondoc.v benchmarks/http_arena/corpus/json`, macOS arm64; the corpus is HttpArena's `scripts/json_bodies.py --ensure benchmarks/http_arena/corpus/json` |
| E193 | `vix.jsondoc` owns every string and number in its own buffer, so `Doc.encode` reads nothing from the request bytes: parses the 4096-body HttpArena corpus at 510 MB/s and parses, reorders and encodes at 288 MB/s, against 558/304 before the copy and 518/274 for the old benchmark parser. `validate-json.py` passes 24/24 and `check.sh` passes 19/19 with a database, 18/18 without. | `v -prod run benchmarks/jsondoc.v benchmarks/http_arena/corpus/json`, macOS arm64; `validate-json.py` and `check.sh` |
| E194 | The transport `Date` line is within run-to-run noise on a serialized response: `write_response` 29 ns/op against `write_response_dated` 29 ns/op for a 200 with one header and a 12-byte body (28 against 30 in an earlier run), 1M iterations, second pass; the per-worker cache formats once per second with `time.write_http_header` and allocates nothing per response. | `env VIX_BENCH=1 v -prod -stats test adapter/kit/write_bench_test.v`, macOS arm64 |
| E195 | The reusable response body buffer costs 48 B in `Response` and `Ctx`: `sizeof(Response)` 176 B (was 128), `sizeof(Ctx)` 448 B (was 400), `sizeof(Body)` 32, `sizeof(Reply)` 64, `sizeof(Bytes)` 1. | `v -prod run benchmarks/ctx.v`; `v test response_test.v ctx_test.v conn_test.v` (macOS arm64) |
| E196 | `Response.json` writing into the reused response buffer costs 117 ns/op / 16.1 B/op for the small DTO against 151 / 303.9 through `json2.encode` and `bytestr`, and 6.93–7.04 µs / 23.6 B for the 50-item page against 8.10 µs / 24 512.6 B; the residual 16–24 B/op is the harness, not the body. | `v -prod run benchmarks/response_body.v`, macOS arm64, second pass |
| E197 | Rendering the 96 KB HTML page through `Response.html_bytes` costs 13.4–14.2 µs / 516 B/op against 18.2–21.3 µs / 385 408 B for the builder→string→`Response.html` path (20.7 µs / 385 409 B before the change); a prebuilt string stays 1.1–1.6 µs / 16 B. | same as E196 |

---

## 2. Decisions

| ID | Decision | Why |
| --- | --- | --- |
| D0 | Language is V. | pre-existing repo |
| D1 | Composable dependency-free core plus opt-in modules; performance work later. | author: A + B now, D later |
| D2 | Interchangeable adapters behind a `vix.Server` interface, like Phoenix. | author |
| D3 | Centralized routing in one or two route files, registering controller methods and standalone functions. | author; E1 |
| D4 | A handler returns a response value and reports failure through `!`; `mut ctx` is the streaming escape hatch. | author; revisited before the freeze |
| D5 | v0.1 is the core only; the public API is reviewed before the parity release. | author |
| D6 | Audience: own projects and the V community, no deadline. | author |
| D7 | Middleware is tower/Rack style: `fn (Handler) Handler`, order = call order, `before` as sugar. | E7, E13 |
| D8 | *(partly superseded by D62; the `Ctx` field is amended by D95)* Two tiers: dependencies in one dedicated `voidptr` field with `ctx.app[T]()`, request-scoped values in a lazily allocated `[]StateKV`; params are `[]ParamKV`, never maps. | E12, E32, E33, E44, E59 |
| D9 | *(middleware half superseded by D107; the directory clause by D75; the submodule list gains `url/` in D103)* Sources at the repository root, one module, optional parts as submodules; dependency direction always inward. | E9, E78 |
| D10 | Router: `{id}` and `{*path}`, match on the raw percent-encoded path, static > param > wildcard regardless of registration order, 405 with `Allow`, strict trailing slash, case-sensitive, host filter reserved. | braces are illegal unencoded, so they are unambiguous; specificity priority is order-independent |
| D11 | No hard dependency on `veb`. | D1 |
| D12 | *(superseded by D25)* Typed extractors in an opt-in `extract` module. | |
| D13 | *(superseded by D92)* Response API is builders plus chainable `.header()`/`.cookie()`/`.status()`. | |
| D14 | *(amended by D66, D80, D113)* Errors: `HttpError{status, code, kind, message}`, `Accept` negotiation (problem+json, HTML, text), dev shows the message and prod the code, custom `error_handler`/`on_status`, anything else is a 500. | author |
| D15 | *(superseded by D168)* Static files are the framework's own middleware: mime, ETag, `Last-Modified`, `Range`, compression, traversal guard. | author |
| D16 | The in-process client is the primary test layer; socket tests only for adapters and wire behaviour. | E18 |
| D17 | `Ctx` is per-request and never shared; `App` is thread-safe or read-only after startup; no globals, no hidden pool; correctness never depends on pooling. | E19 |
| D18 | *(the `reuse_ctx` knob is removed by D93)* `Ctx.reset()` is core API and reuse is opt-in; correctness must not depend on either mode. | E19, R2 |
| D19 | Bootstrap is code plus environment override (`VIX_ADDR`, `VIX_ENV`, `VIX_WORKERS`, `VIX_REUSE_CTX`, `VIX_SHUTDOWN_TIMEOUT`); no config file. | author |
| D20 | *(superseded by D143)* v0.1 ships SSE and file responses; WebSocket is deferred. | |
| D21 | "Done" = code + tests + README + examples + `v doc` on every public symbol + benchmarks + CI. | author |
| D22 | *(superseded by D92)* `Handler = fn (mut c Ctx) !Response`. | |
| D23 | *(superseded by D92)* `Response.body` is a sumtype, `Response.headers` a slice, never a map. | E44 |
| D24 | *(the serializer clause is superseded by D83)* Adapter #1 is `fasthttp`; TLS is terminated by a proxy, `nethttp` arrives in v0.2. | the only single adapter with SSE and files |
| D25 | Manual parsing is the documented default; `extract` is dropped from v0.1. | author; 15 vs 50–65 ns |
| D26 | Middleware at four levels — global, pipeline, group, route — in that order, unwinding in reverse. | author |
| D27 | Controllers are plain `@[heap]` structs with `&self` methods, registered explicitly; no base class, no attributes. | E5, E76 |
| D28 | *(superseded by D57 for `after`)* `before`/`after` are sugar over middleware. | |
| D29 | *(the `Ctx` field is amended by D95)* Dependencies live in `App` plus one dedicated `voidptr`; `Ctx[A]` generics are rejected. | E33 |
| D30 | Global state lives in the user's `App` struct; request-scoped values go in `ctx.state`. | E32, E33 |
| D31 | Conn-in/conn-out is rejected: handlers return a response, so answering is a compile-time obligation. | E34, E35 |
| D32 | Custom attributes are used for exactly one thing: DTO validation. | E36, E39 |
| D33 | `validate` moves to v0.2; v0.1 ships `Request.json[T]` only. | scope |
| D34 | *(superseded by D92)* Method-style response sugar on `Ctx`. | |
| D35 | No OpenAPI in v0.1 and no attribute-based schemas ever; v0.2 ships a typed builder. | E37, E39 |
| D36 | Named routes ship in v0.1 with enum-typed names; `r.get` is generic over the target. | E47–E51 |
| D37 | *(partly superseded by D58)* `Ctx` is small and borrows from the adapter: ≤ 256 B, no `http.Request` inside. | E46 |
| D38 | Naming depends on scale: a hand-written enum up to a few hundred routes, the generator above ~1000. | E55 |
| D39 | Naming is opt-in; every route has a free id = its pattern, which logs and metrics use. | 1000 enum members buy nothing |
| D40 | Enums are per module and namespaced by type. | E47, E48 |
| D41 | *(the `url_for` clause is amended by D95)* Enum paths are relative to the mount point. | E57 |
| D42 | Third-party middleware is plain `vix.Middleware` values: no registry, no manifest, no global state. | E60–E63 |
| D43 | *(the global half is superseded by D115)* The chain is composed once at registration and stored in `RouteEntry`. | E64 |
| D44 | Coupling middleware to `vix.Ctx`/`vix.Response` is accepted. | the shape is the portable part, not the types |
| D45 | One `vix` module holds the types and the router; only optional or heavy parts are submodules. | E66–E68 |
| D46 | *(superseded by D93)* `reuse_ctx` is forced on under `-prealloc`. | |
| D47 | Borrowed data in `Ctx` is private; handlers see copying accessors only. | V has no lifetimes |
| D48 | GC is a first-class test target: a soak with a bounded heap and a bounded p99, won by allocation rate ≈ 0. | E73 |
| D49 | `App` keeps the user's app alive with a closure anchor; the docs require `@[heap]` on it. | E71 |
| D50 | The flat edge-list router is deferred to v0.2; `Node` internals stay behind functions. | E72 |
| D51 | Copy-by-default: borrowed data never leaves `Ctx`; accessors copy once and cache. | V has neither lifetimes nor refcounted slices |
| D52 | *(superseded by D92)* `Response` by value is a deliberate trade-off. | |
| D53 | `ctx.state` carries a runtime type tag; keys are namespaced by convention. | E70 |
| D54 | TLS is out of scope for v0.1; the docs say "behind a TLS-terminating proxy". | author |
| D55 | `around` middleware is the primary form and `before` is sugar; `after` cannot see a handler error. | E-demo: a `with_tx` middleware cannot be a `before`+`after` pair |
| D56 | Copy-on-access is the default, with `raw_body()`/`raw_header()` as a documented escape hatch. | E77 |
| D57 | `vix.after` is removed, `vix.before` stays; post-processing is a raw `Middleware`. | `after` promises a rollback it cannot do |
| D58 | `Ctx` borrows the request through one private `&RawRequest`. | E80 |
| D59 | `RawRequest.query` is the bare query component; `+` decodes to a space in query values only; duplicates return the first value. | the adapter splits the target once |
| D60 | Query parameters are read by an allocation-free scan, never materialized; a malformed escape stays literal. | E81 |
| D61 | *(the split clause is superseded by D140)* `RawRequest` carries the raw header block and `header()` splits it lazily. | E43, E80 |
| D62 | `ctx.try_get[T]` is renamed `ctx.get_opt[T]`. | the stdlib reserves `try_*` for a fallible attempt |
| D63 | *(partly superseded by D92)* Minimal response shapes: no variant carries a content type, `CookieOpts` defaults to `path: '/'`, `http_only: true`, `same_site: .lax`, and a builder returns a modified copy. | one source of truth for `Content-Type`; a `Secure` default would drop cookies without TLS |
| D64 | *(partly superseded by D93)* Under `-prealloc` the adapter wraps each request in a `prealloc_scope_*` arena, left before serializing and freed after the write. | E84 |
| D65 | The arena and the request scratch belong to a logical task, not an OS thread: no thread identity in request code, scratch as a leased slot. | the arena is TLS; two interleaved tasks would free each other's memory |
| D66 | `HttpError` does not embed `Error`; it declares `implements IError` and provides `msg()`/`code()`. `fail` takes `@[params] FailOpts`, rendering takes `@[params] RenderOpts{accept, env}`. | E86, E87, E63 |
| D67 | *(amended by D92)* Header names are an enum in the API and strings in storage; `_custom` forms take arbitrary names; builders stay infallible and validation happens at the write. | a typo becomes a compile error; the serializer is the one place a `\r\n` becomes splitting |
| D68 | *(amended by D95)* `url_for` percent-encodes every value and leaves `/` literal only in `{*rest}`; `route_names()` is sorted; `check_names[T]()` fails at startup. | a value with `/` or `?` would not round-trip |
| D69 | API review before phase 4: `RouteOpts`, generic `handle`, `!`-returning `Group.pipe`/`group`, panicking `app[T]()`, empty-string accessors on a zero context, named `@[Path]` errors, builders all start at 200, `method()`/`route()` on `Ctx`. | every item is cheaper before the freeze |
| D70 | A miss is a 404 and a method mismatch a 405 with `Allow`, both rendered by the error renderer. | one error shape |
| D71 | *(amended by D93)* `Options.env` and `reuse_ctx` are optional (`?Env`, `?bool`); the other fields use the zero as "unset"; code always wins over the environment. | E99 |
| D72 | An adapter is a value passed to `App.run`; there is no registry and no `register_adapter`. | E100 |
| D73 | `App.configure(opts) &App` merges only the fields the caller set; `listen(addr)` is its sugar. | options must be reachable from code |
| D74 | The in-process client is a `vix.test` submodule over the public `App.serve_into`; `App.serve(raw)` is the one-shot wrapper. | a submodule can reach nothing private, which is the point |
| D75 | `vix/alias.v` aliases the import path `vix` to `@VMODROOT`, so the checkout name does not matter. | E103 |
| D76 | Every request limit is enforced by the dispatcher and is an `HttpError`: body 413, headers 431, deadline 504, concurrency 503; `Limits` is `@[params]` and a zero field means the default *(the zero-means-default rule for the request deadline is superseded by D185)*. | one request can exhaust memory; the defaults sit inside E105 |
| D77 | *(superseded by D82)* A route declares its own body limit. | |
| D78 | Graceful shutdown is `App.stop()`, an atomic flag the dispatcher reads and a bounded wait; the signal handler only raises an atomic flag and writes one byte to a pipe, and a watcher blocked on that pipe calls `stop`. | a signal context allows neither allocation nor a lock (E109), and a blocking wait costs no timer |
| D79 | *(superseded by D92)* One recover frame around the dispatch and two hooks. | |
| D80 | *(superseded by D92)* The hooks take `mut c Ctx`. | |
| D81 | *(reuse_ctx clause superseded by D93; writer superseded by D83)* The adapter copies nothing into `RawRequest` and reuses one per worker. | |
| D82 | There is one request-body limit per application; per-route body limits are removed. | the dispatcher's check runs after the transport buffered, so a per-route limit protects nothing |
| D83 | *(amended by D92; shared by D152)* The adapter owns the HTTP/1.1 serializer: one sizing pass, one `vmemcpy` pass, one real `Content-Length`, transport headers from a handler dropped, `204`/`304` bodyless, `HEAD` without a body. | E41, E112; two lengths or a length beside a chunked framing is a smuggling pair |
| D84 | *(builders amended by D92; the writer is `io.Writer` by D125)* A `Stream` body carries a producer and the writer is an interface the adapter implements. | one function pointer, no `flush` |
| D85 | *(signatures amended by D92; the slot clause by D116)* The adapter writes `File` with sendfile, `Stream` chunked over a takeover, and strips a `HEAD` body; a producer that fails closes the connection without the terminator. | E23; a missing terminator is the only signal a body was cut |
| D86 | *(superseded by D100)* The scratch slot is leased by the dispatcher and read through a plain generic cast. | |
| D87 | *(the `reuse_ctx` clause is removed by D93)* The adapter opens one arena per request under `-prealloc` and leaves it before serializing. | E84; writing into the connection buffer inside the scope would free it |
| D88 | *(amended by D115)* The dispatcher answers `OPTIONS` for every known path with a bodyless `204` and `Allow`. | RFC 9110 wants `Allow`; a registered route always wins |
| D89 | The adapter decodes a chunked request body in place before the arena opens. | E116; the decoded bytes never outgrow the encoded ones |
| D90 | A `File` response answers one byte range; a multi-range or malformed header is ignored; a short read is a 500. | `multipart/byteranges` needs a second body writer, and RFC 9110 lets a server ignore it |
| D91 | Every header the framework writes is spelled by `HeaderName`, and `vix.request_header` exposes the raw lookup to an adapter. | one canonical spelling instead of the same literal in three modules |
| D92 | *(the snapshot name is superseded by D98; the flat fields by D99)* The response lives in `Ctx`; `Response` is only the snapshot the in-process client reads. `Handler` is `fn (mut c Ctx) !`. | five middleware layers measured 0.93 µs/req with a returned value and 0.508 with the block on the context (E121) |
| D93 | `reuse_ctx` is removed: every request gets a `Ctx` value and the adapter reuses only the `RawRequest` and the header block. | measured inside the noise (0.331/0.491 against 0.331/0.494 µs) |
| D94 | The header-count check is bounded by the limit, not by the block. | the work spent enforcing a limit must be bounded by it (E123) |
| D95 | The context holds the `App` pointer, so `c.path_for`/`c.url_for` work without a captured pointer and `app[T]()` is one field away. | E125, E126 |
| D96 | `url_for` is the absolute form — `Options.base_url` plus `path_for` — and an unset or malformed base URL is an error. | behind a proxy the framework cannot derive the public scheme |
| D97 | *(the header-clearing clause is amended by D114)* The error renderer is a replaceable strategy and its default is the public `Ctx.render_error(err)`, called with a clean response and the status pre-filled. | the call site belongs to the dispatcher, which covers the paths a middleware never sees |
| D98 | *(amended by D99)* The finished answer is `Reply`; `Response` is left for the live response half. | a handler never returned `Response` |
| D99 | `Ctx` is two named halves, `req Request` and `resp Response`; lifecycle accessors stay on `Ctx`. | the direction becomes structural, and the split is layout-neutral (E128) |
| D100 | Request scratch is keyed per middleware (`ScratchKey`), leased per request and resets itself through `Resettable`. | E129–E132 |
| D101 | *(the name and the `gzip bool` are superseded by D107 and D111; the middleware form by D168)* The static mount owns the representation and the conditional request, not the framing: `Range` stays with the adapter. | the mount owns the `stat` that produced the validators; one implementation of range framing |
| D102 | `write_file` honours `If-Range`: a range is answered only against the validator the client holds, strongly compared. | a resumed download of a changed file otherwise corrupts silently |
| D103 | The pure URL primitives live in `vix.url`; the scanners that read borrowed bytes stay private in `vix`. | three modules had drifted into three hex decoders |
| D104 | The media-type table lives in the core as `vix.mime_for`. | two byte-identical copies could drift |
| D105 | The chain element is `Middleware` and the per-request scratch is `scratch`. | the Go canon; `worker` was wrong twice over |
| D106 | *(the factory name is superseded by D107; the chain clauses by D115)* The logger is a middleware with a function sink, and its route id is the matched pattern. | a flat record plus a sink: the framework decides the fields, the caller the format |
| D107 | Each middleware is its own package under `middleware/`, named after the concern, and its factory drops the prefix (`logger.new`, `cors.new`). | one module compiled every middleware into every importer: 20 496 B for a logger-only program (E139) |
| D108 | `assets.serve_file` writes the validators for a file a handler names and resolves no path. | a mount cannot express one file; a route already names it |
| D109 | A static mount can be indexed once at registration (`StaticOpts.scan`); `auto` indexes a `mount` and keeps a `handler` live; the index is the only lookup and is a snapshot. | E140, E174 |
| D110 | `StaticOpts.skip_hidden` refuses a dot segment in both lookup modes and filters nothing else; off by default. | veb silently drops extensionless files; `/.well-known/` is legitimate |
| D111 | `StaticOpts.encoders []Encoder` replaces `gzip bool`; the mount imports no codec; compression stays off by default. | the framework links nothing and the caller decides what to carry (E141) |
| D112 | A mount can answer from a pre-compressed sidecar (`StaticOpts.precompressed`), chosen before an encoder, never for a `Range`. | one `lstat` against a per-request encode (E142) |
| D113 | *(the placement clause is superseded by D115)* Panic recovery stays in the dispatcher; there is no `recover` middleware package. | `fasthttp` recovers nothing and a middleware never sees a 404 or a limit rejection |
| D114 | `middleware/request_id/` gives every request an id from `vix.uuidv7` and commits the response header so an error render keeps it. | E143, E144 |
| D115 | Global middleware wraps the dispatcher (`App.use`), composed once, and the core recover frame is the head of that chain. | a 404, a 405, an `OPTIONS` and a limit rejection must enter the chain (E145) |
| D116 | The per-request setup (`core_setup`) runs before the user chain; the busy 503 and the shutdown 503 sit on opposite sides of it. *(the deadline a global middleware sees is opt-in since D185)* | a global middleware must see a real deadline and a leased slot |
| D117 | A malformed method enters the chain as `Method.unknown`; `register` rejects it. | the global chain promises every request the same treatment |
| D118 | A 405 carries `Allow` on the error, and the renderer writes it after trimming the block. | `keep_header` committed a header the 404 path dropped |
| D119 | Global middleware is registered with `App.use`; `Router` has no `use`. | the `App` owns the dispatcher the chain wraps |
| D120 | Registration is refused once `run` takes the adapter. | the registration data is read on the request path without a lock |
| D121 | `on_status` is a list and `on_panic` is a separate hook, both on the `App`. | two observers competed for one field; `Ctx` sizes stay pinned (E143) |
| D122 | `middleware/cors/` grants cross-origin access and answers a granted preflight itself, before the match. | E146; a middleware that only adds headers cannot set `Allow-Methods` or answer an unknown path |
| D123 | `middleware/timeout/` narrows the request deadline for its scope; the dispatcher still renders the 504. | V has no cancellation, so a timeout bounds what the client is told, not the CPU |
| D124 | The request body is a `BodySource` (`Buffered \| Streaming`) and a handler reads it once, as a string or a stream; `raw_body()` is removed. | one representation for both transports, and a silent empty second read is worse than a 500 |
| D125 | A stream producer writes into `io.Writer`; `StreamWriter` is gone. | the stdlib writers compose with a producer for free |
| D126 | A streamed body is read into the buffer the returned string points at, growing only after a one-byte probe. | one copy instead of three, no doubling on an exactly-announced body (E148) |
| D127 | A `multipart/form-data` body is parsed once, in wire order, all or nothing; a buffered part is a view; `Part.save` accepts one path component. | vlib's parser copies every part and has no limit or error |
| D128 | `Request.json[T]` decodes from a view when the body is buffered, from the reader when it streams, and answers `400 invalid_json` for a non-JSON body. | the decoder only reads the body once (E153) |
| D129 | `Multipart.field(name) ?string` and `Multipart.file(name) ?Part` are the named lookups. | an Option tells an empty field from an absent one |
| D130 | A streamed body reports whether it was drained (`body_drained`) and the adapter decides whether to `discard_body` or close. | only the adapter knows whether it will reuse the connection |
| D131 | A streamed *file* part spills to an exclusive temp file past `MultipartOpts.memory_threshold`; a buffered part stays a view; a field never spills. | the limit bounds a body, not the memory it costs |
| D132 | SSE events are encoded by the core (`SSEEvent`, `SSESender`), and the encoder is injection-safe by construction. | `'data: ${value}'` is one keystroke from injecting a field (E154) |
| D133 | A handler can take its connection away from the adapter: `Conn` in the core, `Takeover{none, takeover, detach}` in the `Response` padding, full hijack. | WebSocket and a worker-free SSE stream are the same missing primitive; E143, E159 |
| D134 | The adapter hands the connection over and never touches it again; the mark is read before the body switch. | a serializer cannot share the connection with a handler writing its own head |
| D135 | A detached connection is served by `vix.rt` on one OS thread and tracked by the application, which closes it first on shutdown. | V has no green threads; E161 |
| D136 | `vix/hub` is the framework's own loop: one epoll or kqueue descriptor per thread, a self-pipe wake, a timer heap, an injected clock. | E161; vlib's reactor is Linux-only and WebSocket-only |
| D137 | *(extended by D144)* The hub is byte-oriented: a connection is a descriptor with a fixed read buffer, a bounded output queue and a close handshake; a slow peer is closed at the limit. | a blocking `send` would hold every connection behind one slow client |
| D138 | An SSE head is built by the runtime (`rt.sse_head`), never by a handler. | a stream has no length, so a hand-built head is wrong by construction |
| D139 | *(the location clause is amended by D157)* The three request slices can be handed to `Ctx` before the request; the contract is capacity, not length. | E157, E158 |
| D140 | The request path borrows before it copies: the method is folded in a stack buffer, a static segment is matched on a view, a header value is copied only when matched. | 48 B of copies per request (E155) and a faster lookup (E156) |
| D141 | The application owns the optional hub: `App.hub` creates it once, `run` starts it, `stop` closes it after the detached set and before the request drain. | a deployment shape, not a second mandatory subsystem |
| D142 | The hub's default read buffer is 3072 bytes. | 4096 is the one size that costs twice as much as it asks for (E162) |
| D143 | *(extended by D145)* WebSocket is a plugin on the hub and owns the handshake and the framing; the connection is taken with `detach`, not `takeover`. | importing `net.websocket` costs 43 s and 275 KB (E166); `takeover` would close the socket the hub watches |
| D144 | The hub's state is owned by the loop thread; a protocol hands it a connection with `Hub.post`, and `on_shutdown` runs before the close handshake. | the first symptom of a foreign `attach` was a timer that never fired (E167) |
| D145 | The WS surface carries the handshake and the close: `WsRequest`, `close_code`/`close_reason`, a validated close code, an oversized message as an error. | `on_close` without a code cannot tell a normal close from a drop |
| D146 | Blocking work runs on an application-owned bounded worker pool (`vix.pool`): `submit` never blocks, no handle, no cancellation, FIFO. | V has no async, so a server needs a cap on blocking work, not a scheduler (E171) |
| D147 | SSE on the hub is a plugin (`plugin/sse`), and a stream is a handle a handler sends events through. | the hub is bytes, so SSE belongs next to WebSocket |
| D148 | A form is one accessor over both encodings (`Request.form() !Form`), cached on the request. | every handler had to know the encoding and whether the body was read; the 8 B are free under GC (E169) |
| D149 | A group registers its own root with an empty target (`g.get('', h)`); the top-level router refuses one. | `g.get('/', h)` cannot answer `/users` because the trailing slash is a different path |
| D150 | `Response.file()` sets the guessed MIME type at build time; an explicit header still wins. | a test and a middleware saw `''` while a client saw a type |
| D151 | The test client has an opt-in cookie jar, and `TestResponse.cookies()` always parses `Set-Cookie`. | a login flow needs the session cookie on the next request |
| D152 | *(the `stable_path` clause is superseded by D157)* The serializer and the per-request arena lifecycle live in `adapter/kit`, shared by every adapter. | a second adapter would copy ~600 lines and drift on framing |
| D153 | `url.local_path` is the redirect guard, re-exported as `vix.safe_return_to`. | a hand-rolled copy accepted `/\host` and `%2f%2fhost` |
| D154 | `Request.target()` returns the raw origin-form target: the path and, when non-empty, `?` plus the query. | the two halves have a non-obvious split, so reassembly belongs to the framework |
| D155 | `Response.delete_cookie(name)` expires a host-wide cookie under `path: '/'`. | forgetting `path` produces a `Set-Cookie` the browser ignores |
| D156 | The test client can seed the cookie jar (`Client.set_cookie`), which turns the jar on. | a seeded cookie that is never sent is the failure the method exists to prevent |
| D157 | The per-worker scratch is `kit.Worker`, so an adapter derives the `-prealloc` lifecycle instead of repeating it. | the header block was seeded and stored in both builds, so under `-prealloc` a worker kept a pointer into a freed scope |
| D158 | The route table is a read-only snapshot of the registration and carries the method. | three consumers need it and none may reach into the trie |
| D159 | A dev error page shows the request identity and the near patterns of a 404, and says there is no stack trace. | a 404 becomes a named route; the frames are gone by the time `recover()` returns |
| D160 | A session is request-scoped state behind a `Store` interface, with a signed cookie store as the default and `Opts.secure` on. | the store boundary is what lets the same middleware run without a database |
| D161 | CSRF is a token bound to the session, checked on every unsafe method, from a header first and a form field second. | a token bound to the session is not a double-submit cookie |
| D162 | Auth is a session id, an application-supplied loader and two middlewares — not a user table and not a generator. | a framework cannot own the user table without owning the database |
| D163 | Config is a convention, not a module: one `fn config() !vix.Options` per application plus `Options.from_env`. | a config module would invent a schema every application translates from |
| D166 | A session id is a bearer token: random, deleted on rotation, swept when expired, `previous_secrets` for a secret rotation, and `Vary: Cookie` on a session-dependent response. | a clock-derived id is a number an attacker guesses; a cacheable session page leaks between clients |
| D167 | `ws.broadcast` frames a message once and publishes it to a topic. | `Hub.publish` fans out bytes, not messages, and the example shipped that bug once |
| D168 | Static files are routes: `assets.mount` registers `GET`/`HEAD` `prefix/{*path}` and the router owns the matching; a miss is the mount's 404, and `assets.handler(prefix, opts, fallback)` is the primitive a SPA uses to serve its index for an unknown path. | a mount is a set of routes; a pre-router middleware duplicated matching and ran on every request |
| D169 | `Request.form_value` is the single-field fast path: a urlencoded body is scanned in place and only the matched value is copied; `FormValue{value ?string}` keeps absent (`none`) and empty (`some('')`) apart. | `form()` builds the whole field list for one field (E172); `!?T` does not exist, and a `(string, bool)` tuple is a sentinel |
| D170 | `plugin/` holds optional features that are neither a `vix.Middleware` nor a `vix.Server`: the hub protocols and the static mount. `middleware/` and `adapter/` stay interface-specific, and a root submodule is a standalone library. | `assets` is optional but plain request/response, so it fits neither bucket |
| D171 | A typed accessor (`query_int`, `param_int`, `param_i64`, `form_int`) answers a missing, empty or malformed client value with a `400` (`invalid_query`, `invalid_path`, `invalid_form`), not a `500`. | the value comes from the client, so a `500` blames the server for a typo |
| D172 | `Options.trusted_proxy` is a CIDR list compiled once by `configure`; a peer outside it is the client and its forwarding headers are ignored. A malformed entry fails `run` and leaves the list empty until then, so the failure closes the door instead of opening it. | anyone can write `X-Forwarded-For`; the list is what makes the header a fact |
| D173 | `Request.client_ip()` answers the peer, the first untrusted hop of the forwarded chain, `X-Real-IP`, or `none` when the request has no peer at all. | an in-process request never crossed a socket, and an empty string is a value a caller would log |
| D174 | The peer address reaches the core through `RawRequest.remote_addr`, and an adapter fills it only when `trusted_proxy` is set. | the lookup is a `getpeername` syscall (E176); the default deployment pays nothing for a setting it does not use |
| D175 | Both event-stream helpers write `X-Accel-Buffering: no`, and a caller that supplies the header itself is refused. | nginx buffers a stream by default and turns it into one burst; every other proxy ignores the header |
| D176 | *(name, location and the adapter seam superseded by D178)* The own transport is `adapter/own`: a hand-written parser that fills `RawRequest` from subslices of the read buffer, one accept loop with `Options.workers` threads on the phase-9 loop, and `Body.File` as a sendfile with an offset. TLS and HTTP/2 stay out and become separate adapters over the same `serve_into`. | `fasthttp` frames a chunked request without decoding it (E116), streams a file only from offset 0, refuses `-prealloc` on kqueue (R10) and carries a race in its BSD backend (E111) |
| D177 | An adapter fills `RawRequest.remote_addr` whenever the peer is cheap to obtain — once per connection, as the own transport does on accept — and asks the kernel per request only on demand (`Options.trusted_proxy`). The logger reads the address on every request, so the field is not tied to one setting. | a per-request lookup costs more than the request it decorates (E177), so the rule has to describe the cheap path rather than the only path |
| D178 | *(the transport-shape clause is superseded by D198)* The framework's own HTTP/1.1 server is `viper`, imported as `vix.viper`, and it is a server rather than an adapter: it owns the transport, keeps its own entry point and its own settings, and does not take the `Server` shape, which exists so that a user can plug in a transport of their own. Its parser fills `RawRequest` from subslices of the read buffer in one pass that finds the newline and the colon of a line together, decodes a chunked body in place while it is read, and buffers the body under `max_body_size`. A bare LF, a folded line, whitespace before a colon, and a `Content-Length` beside a `Transfer-Encoding` are refused before the chain runs. | `fasthttp` frames a chunked request without decoding it (E116), streams a file only from offset 0, refuses `-prealloc` on kqueue (R10) and carries a race in its BSD backend (E111); a contract written for it would carry its shape into the server that replaces it, and the parser lands at 191 ns per 457 B head with strict framing checks (E178) |
| D179 | The request-head scan is C in `viper/scan.h`: sixteen bytes at a time with SSE2 or NEON and a byte loop where neither exists, the state passed and returned by value, and the reason a request is refused returned as a code the V side turns into a response. The chunked decoder, the body and the interface stay in V. | the head is the only part of the transport that touches every request byte, and a bounds check per byte is what V costs (E178); the state travels by value because a `mut` receiver or a `!` return makes the compiler copy the receiver to the heap, which is a `malloc` per request |
| D180 | `hub` exposes its watch seam — `Watch`, `EventFn`, `TimerFn`, `watch`, `unwatch`, `add_timer` and `now` — so a transport can drive its own connections on the loop the application already runs. The hub keeps the backend, the timer heap and the wake pipe; a transport that brought its own loop would put a second reactor in the process and pay for it twice. A callback runs on the loop thread and must not block, a registration is identified by the caller's id and not by the descriptor, and a timer cannot be cancelled: its callback looks the registration up and does nothing when it is gone. | the phase-9 loop already multiplexes descriptors, timers and a cross-thread wake (E121); `viper` needs all three and owns none of them, and the alternative — a second epoll/kqueue in `viper` — duplicates the substrate the project already measured |
| D181 | *(superseded by D182)* A `File` body is streamed from the file in fixed chunks by the transport and not handed to the kernel's copy primitive. `sendfile` measured 25% slower than the loop on macOS arm64 (E181), and on Linux it would be a second path whose C prototype V does not emit from a compile-time branch — an unmeasured branch for one platform against a portable one that is faster where both exist. A file response costs a fixed 64 KiB buffer whatever the size of the file. | E181 |
| D182 | A `File` body is copied by the kernel where the platform has a primitive for it (`sendfile` on Linux and macOS, reached through a small C wrapper in `viper/sendfile.h`), and by a chunked read and write otherwise: a socket that takes a part and then stops resumes the copy where the kernel left it, so no byte is sent twice. The kernel path is 2.1x the loop on Linux (E182), and the earlier decision against it rested on a benchmark whose reader polled before every read, which hid the difference. | E182 |
| D183 | `viper` serves every request inside one `prealloc_scope` arena, which it owns because it owns the loop: the scope opens before the handler, is left before anything reaches the connection buffer and is freed after the response is written, and the context the transport reuses drops the slices that lived in the freed scope. A stream producer keeps the scope current until the body is out, and an arena-owned `File` path is copied into the worker's buffer before the file is opened. | the primitives are the ones the adapter already measured (E121, E175); the connection buffer and the worker's scratch outlive the request and must not grow inside it (E115); a reused context that kept a scope pointer would append into memory the arena reclaimed |
| D184 | The connection a `viper` handler takes is a `hub.Conn`: it answers its descriptor with `fd()`, so a `detach`ed connection can be attached to a hub loop and `plugin/ws` works on `viper` as it does on an adapter. The worker unwatches the descriptor before the handler returns, so the loop that takes it over is the only reader from then on. | the hub watches a connection by number (D137); a taken connection without one was refused by `ws.new` and closed after its `101`, which made the WebSocket plugin silently adapter-only |
| D185 | `Limits.request_timeout` is off by default: a zero means no deadline, unlike every other limit. The deadline cannot interrupt a handler — it only feeds `remaining()` and replaces a response built after it with a 504 — so an application opts in explicitly, and one that does not pays no clock read per request. A transport that reads the clock once per event passes its reading to the core in `RawRequest.now` (nanoseconds in the `time.sys_mono_now` epoch); an opted-in request then costs one clock read, not two, and a transport that leaves `now` zero falls back to the core's own reading. The panic frame stays per request but moves from the chain into `serve_into`: one defer and no middleware layer, while a user recover installed through `App.use` still catches first. | two clock reads per request were 17 ns of the 96 ns `serve_into` on a request that never asked for a deadline (E184); the in-process client now reuses its `RawRequest`, so the heap test measures the transport rather than a per-send allocation |
| D186 | `App.run` waits for a shutdown another goroutine started before it returns, bounded by `shutdown_timeout`. `run` returning is the end of `main` and of the process: a shutdown cut off there skips the drain of the in-flight requests and the close of the detached connections, and under `-prealloc` the arena that holds the transport is released while `stop` is still reading it, which crashed in `viper.Server.shutdown`. The wait is the one `settle` makes, so the promise stays one `shutdown_timeout` and not two; a `stop` that ran before `run` has already finished its wait and is not waited for again. | a 400 ms handler in flight when `SIGTERM` arrives on macOS arm64, `-prealloc`: the process exited in 4 ms and the client saw the connection close without a response; with the wait it exits after the handler and the client gets it. The same server segfaulted in `Server.shutdown` in 5-6 of 12 runs, 0 of 12 with the wait; the GC build and `-gc none` without `-prealloc` never crashed, because only `-prealloc` unmaps the memory at exit |
| D187 | A `viper` connection is accepted with its read buffer and no response buffer: the buffer grows with the answers the connection receives, and `Options.write_buffer` is the backpressure threshold (how much unsent response a connection may hold before the worker stops serving it) and not a size reserved per connection. The capacity stays with the connection once it has grown, so a peer that keeps asking for large answers pays the growth once. | an idle connection is what a transport that holds a million of them holds, and a fixed buffer is 16 GB at the million while the profile's answer is 60 bytes; removing it is 4.4x less memory per connection with no change in throughput (E185), and the two halves of the contract are pinned by `viper/conn_test.v` |
| D188 | The read buffer of a `viper` connection is 4 KiB, the size Go's `net/http` reserves (`bufio.NewReader` and its 4096-byte default), and a request that does not fit grows it up to the application's header and body ceilings. The buffer is what a connection pays for before it has sent anything and it is 94% of the transport's per-connection memory at the old 64 KiB (E186), while the growth it saves is paid once per connection: `on_read` grows only when the buffer is full and the grown capacity stays with the connection object. The `fasthttp` port this transport replaced is the counter-example rather than the precedent: it keeps a 64 KiB read buffer inline in every connection struct. A `read_buffer` the caller sets still wins. | 7 815 against 69 345 B/conn for the same 2000 connections (E186), no change in throughput, and a body over the buffer is already the path the 13 KB `json` answers take |
| D189 | The connection a `viper` handler takes is a view of the one the transport accepted: `ViperConn` holds a pointer to that `net` connection and lives inline in the connection object, so a connection costs no allocation and no second socket struct. The accepted connection is marked non-blocking at accept, which is what makes a taken connection's `read` wait with `net`'s 30 s timeout instead of returning `EAGAIN`, and the transport keeps reading the descriptor with raw `recv` and `send`. | the copy was 232 B of `net.TcpConn` built from the descriptor plus a second `fcntl` per accept, and 285 B of resident memory per connection (E187); nothing needs two `TcpConn` values for one descriptor, and a handler that reads one has to be told it is non-blocking |
| D191 | A handler that detaches a connection allocates on the ordinary heap from that call on, and the framework switches the policy rather than the caller: `Ctx.detach` opens a private heap scope and `App.finish` — the single path out of a request — closes it before the transport frees the arena, with the panic path closing it before the panic answer is rendered. Everything the upgrade keeps — the websocket snapshot, the connection object, its pending buffer, the sender's writer, a decoder, the closure queued on the loop — is therefore built after the detach and survives the request, and no call site names the arena or wraps anything in `unsafe`. A value built before the detach is still the arena's, so the two places that keep one copy it: the negotiated subprotocol, because the handshake has to answer 400 before the connection is taken, and a stream's topic list, which `opened` reads on the loop thread. The rule of D190 is the same one; it lives here because the framework owns the lifetime — the arena is the transport's and the connection object is the plugin's, so a caller has nothing to pair up. | without it the upgrade reads the next request's memory: the websocket dies with `SIGSEGV` in the close path and the SSE stream with an invalid access in `send` (E189) |

| D190 | A closure that outlives the request that created it is built outside the request arena, between `prealloc_heap_begin` and `prealloc_heap_end`. `hub.post` is the case: the loop runs the closure after the handler returned, and under `-prealloc` the request's scope is freed by then, so the closure would read whatever the next request on that thread captured. The hub cannot do it for the caller, because the environment is allocated where the closure is written and not inside `post`, so the rule is on the caller and the doc comment states it. | `benchmarks/http_arena`'s `/delay` handover queues one closure per request: without the heap scope the loop attached one connection's descriptor twice and never the other's, and the process died with `SIGBUS`: 5 of 5 runs of 16 connections × 10 sequential requests failed and so did 3 of 3 `check.sh` runs; with the heap scope 60 runs of 5 connections × 20 requests and 5 `check.sh` runs were clean, under `-prealloc -gc none` (E188) |
| D192 | *(superseded by D193)* Dynamic JSON documents live in the optional submodule `vix.jsondoc`, not in the core or a benchmark application: `parse` builds a flat tape that keeps each number's source span, decodes escaped strings into a side buffer and exposes `Value.kind`, `len`, `at`, `key`, `value` and `swap`, and `Doc.encode` writes it back. The module imports only the standard library and the root does not import it, so an application that does not need a document links none of it. | the arena's standard mode requires the framework's own binding or standard JSON library and forbids carrying a parser in the entry; `json2.Any` loses the integer/fraction type (`1.0` becomes `1`) and accepts unescaped control bytes in strings, while the flat tape passes `validate-json.py` 24/24 and runs at 558.1/304.3 MB/s (E192) |
| D193 | Dynamic JSON documents stay in the optional submodule `vix.jsondoc`, and the document owns every value: `parse` copies each string (decoded when escaped) and each number's text into its own buffer, exposes `Value.kind`, `len`, `at`, `key`, `value` and `swap`, and `Doc.encode` writes from the document without reading the input bytes. | the arena's tuned JSON rule forbids splicing any object, array or string from the request text into the response and requires the whole body parsed into a data structure before the response is written; the owned copy satisfies it while keeping `validate-json.py` 24/24 and 510/288 MB/s (E193) |
| D194 | HTML escaping lives in the core as `vix.html_escape`: it escapes `&`, `<`, `>`, `"` and `'` in one scan, uses `&#34;` and `&#39;` for quotes, and returns the input unchanged when nothing needs escaping. | the error pages and HTML handlers need the same five-character escape; one implementation avoids drift and the single scan and no-copy clean path keep it cheaper than a double-pass stdlib helper |
| D195 | *(the body-shape clause is amended by D199)* Response compression lives in the framework as `vix.middleware.gzip`: after the handler it compresses an eligible `Text` body of at least 256 bytes and a compressible content type (`text/*`, JSON, JavaScript, XML, SVG) with gzip when `Accept-Encoding` allows gzip, sets `Content-Encoding: gzip`, and adds `Vary: Accept-Encoding` to every compressible response. It honours q-values (`gzip;q=0` refuses, `*` grants) and the `x-gzip` alias, and leaves alone a body that is already encoded, a `File` or `Stream` body, a binary content type, and a status without a body. It compresses on every request and keeps no copy; the `Accept-Encoding` parser allocates nothing. | the arena's `json-comp` standard rule requires the framework's built-in response compression, not a compressor called from the handler; one middleware serves the profile and any application, and the per-request path keeps the profile's no-cache rule |
| D196 | `vix.jsondoc` is the framework's standard dynamic JSON document model: an application whose document shape is not known imports the optional submodule, reads the body with `Request.body_str`, parses it with `jsondoc.parse`, edits `Value`s, and writes the response with `Doc.encode`. The root does not import the module, so an application that does not need a document links none of it. | the arena's `json` standard rule requires the framework's own binding or standard JSON library into its document model; declaring `jsondoc` the standard model keeps the parser out of the benchmark application and the optional import keeps the core dependency-free (D193) |
| D197 | *(the size clause is amended by D199)* The transport owns `Date`: each adapter writes one IMF-fixdate line from a per-worker `kit.DateCache` for every response it serializes, refreshed from the loop clock (`h.now()` in `viper`, the system clock in `fast`) at most once per second, and a handler's `Date` (`.date` in `HeaderName`) is ignored like the other transport headers. `kit.Head` carries the complete line, `write_response_dated` writes it, and `write_response` keeps the undated form for in-process callers. A rejection the underlying transport produces before the handler runs, such as fasthttp's oversized-body 413, is outside this path. The cache lives on the worker and the line on the stack, so `Ctx`, `Request` and `Response` keep their sizes. | RFC 9110 requires an origin server with a clock to send `Date`; the transport already owns framing and connection lifetime (D83), and a per-worker cache avoids formatting or allocating the line per response (E194) |
| D198 | `viper` implements `vix.Server` and is constructed with `viper.new(opts)`; an application launches it with `app.run(viper.new(opts))`, the same contract as an adapter (`app.run(fast.new())`), and there is no separate `viper.serve` entry point. `viper.Options` keeps the transport settings (buffers, connection limit, timeouts), while `App.listen`/`App.configure` and the environment keep the deployment settings; `App.run` owns signals, shutdown and the hub loop for every transport. | one launch contract for adapters and the native server, with no second entry point to document or drift; `viper.Server` already had the `Server` methods, so the change exposes the constructor instead of maintaining a wrapper |
| D199 | An in-memory response body can be built in a reusable byte buffer instead of a string: `Body` gains the marker variant `Bytes`, `Response` owns `body_buf []u8`, `json` encodes with `json2.encode_append` into it, `bytes(produce)`/`html_bytes(produce)` let a handler render into it, the serializer copies `Text` or `Bytes` in one pass, `snapshot` materializes `Bytes` as `Text`, gzip/logger/assets handle both, and `kit.Worker` seeds/stores/detaches the buffer (arena-owned under `-prealloc`). The body is finished when the handler returns, so middleware, gzip and the error renderer still see it; direct socket writing is rejected for JSON/HTML because it forces chunked framing, loses `Content-Length` and holds a worker. | no intermediate string or per-response body allocation on JSON and generated HTML (E195–E197); the prebuilt `Text` path stays unchanged, at +48 B per `Response`/`Ctx` |

---

## 3. Open questions

None. A new decision is a new dated row; an old one is marked superseded, never edited.

---

## 4. Rejected and deferred ideas

| Idea | Status | Why |
| --- | --- | --- |
| Attribute-based routing | rejected | routes are centralized (D3) |
| Mutable-receiver controller method values | rejected | E4, E5 |
| Onion-style middleware | rejected | same speed as tower (E13), more machinery |
| `Ctx[T]` generic over the app type | rejected | it forces every handler, middleware, plugin and test helper to be generic over `A` |
| `map[string]Any` sumtype bag | rejected | every user type joins `Any`; runtime type errors |
| `:id` path params | rejected | `:` is legal in URLs (D10) |
| Custom types in extractors | rejected | E15 |
| Parser registry for extractors | rejected | needs `__global` and a comptime cast that does not compile (E15) |
| JSON round-trip to decode params | rejected | no coercion, ~µs per request |
| Args-struct and inline-param extractors | rejected | author: overcomplicated; +35 ns and no advantage (E25, E29) |
| `...args` spread for user input | rejected | silent conversion (E11, E21, E26) |
| Conn-in/conn-out | rejected | E34, E35 |
| Attributes on standalone handlers or for route metadata | rejected | E36, E39 |
| OpenAPI schemas via attributes | rejected | E37 |
| One-pass header validation | rejected | the shipped form compiles to `memchr` and wins 2.3–5.7x (E124) |
| `fasthttp` as the only backend, batteries included | deferred | D2, D5 |
| Ranged `File` body, flat edge list, per-route body limit, `pool.pending`, green threads, `nethttp`, TLS, HTTP/2 | deferred | see `ROADMAP.md` → *v0.2 backlog* |

---

## 5. Risks and known gaps

Severity: **H** can force an architectural change, **M** costs rework, **L** is an annoyance.
Every risk that was open during the build is closed here with its state at 0.1.0; a new one
starts a new row.

Closed: R1 (D54), R2 (D93, E75), R3 (the `unsafe` is two functions in `state.v`, and no V GC
mode moves an object), R5 (the DX story is pipelines, typed errors, the test client and
`ctx.*` sugar; manual parsing stays, D25), R6 (D158), G1 (D78), G2 (D76, E105), G3 (D106),
G4 (D85), G6 (D70, D88), G8 (D36). Moved to the `v0.2` backlog: R7, R8.

R4, the surface of "core only" (D5), is settled by measurement instead of a budget: 6541
lines at the repository root and 18 581 across every non-test source, in 18 submodules that
the root does not import. A program that imports `vix` links the root module and nothing else,
so D5 holds for the dependency graph; the line count is what the middleware a release has to
ship costs, and each package is an opt-in import.

| # | Risk | Sev | State at 0.1.0 |
| --- | --- | --- | --- |
| R9 | A future M:N scheduler breaks every per-thread assumption at once | H | open: D65 states the obligations, and `-prealloc` degrades to unsupported instead of corrupting |
| R10 | `-prealloc` is unsupported on the kqueue backend: the append handler gets a fresh `out` buffer per request that is never reclaimed (9.24 KB/req for a 2-byte response, 28.88 KB for 4 KB) | M | open: `fast.run` refuses the combination, the adapter's `-prealloc` tests are Linux-only; the fix is the own transport (D176) |
| G5 | `HEAD` is not routed to the `GET` route of the same path | L | open: a `HEAD` route is registered explicitly; the adapter half is D85 |
| G7 | Trailing-slash redirect defaults | L | open: an opt-in middleware, not a default |
| G9 | An around middleware cannot change the status of a started `Stream` | L | open: documented; the pre-header half is D79 |
| G10 | A library that lazily initialises a process-global inside a request allocates it in the arena, which `-prealloc` frees — `json2` does this for encode and decode (E117, D128) | M | open: a warmup call before the server starts; the fix belongs in `json2` |
