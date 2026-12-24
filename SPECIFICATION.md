# vix — Design Specification

Status: **0.2.0** · Created: 2026-06-06 · Updated: 2026-12-18

Single source of truth for vix: one row per decision (`D*`) and per measured fact (`E*`).
Nothing may contradict a row here. A new fact or decision is a new row; an old one is marked
`*(superseded by DNN)*` and never rewritten, and a fully superseded row keeps only its id and
marker. The full argument behind a row lives in the commit that added it — this file keeps the
decision, the number and the command that reproduces it.

---

## 1. Environment facts

| Fact | Value |
| --- | --- |
| Language | V 0.5.3, commit `e205066a` or newer |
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
| E95 | *(the per-request number is superseded by E215)* Middleware: no layer 0 ns, 3 layers pre-composed 9 ns (3.0 each), composed per request 899–907 (100x). | `v -prod run benchmarks/middleware.v` |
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
| E121 | *(superseded by E175)* | — |
| E122 | `append_header(.etag, ...)` costs 26 ns, `append_header_custom('X-Plug-1', ...)` 32 ns. | `v -prod run benchmarks/ctx.v` |
| E123 | The bounded header-count check moves `/` from 0.335 to 0.320 µs/req; `/plugs` unchanged. | retired local compare harness (historical) |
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
| E134 | *(superseded by E173)* | — |
| E136 | Reading `st_mtimensec` through `C.stat` does not port: it fails a consumer build with `no member named 'st_mtimensec'`. Both forms cost 1295–1301 ns. | consumer build |
| E137 | A JSON log line 416 B / 299 ns, text 240 B / 86 ns, the rejected shape 2368 B / 479 ns; end to end +105 ns (+208 B) for text and +255 ns (+416 B) for JSON. | `VIX_BENCH=1 v -prod -stats test middleware/logger/logger_bench_test.v` |
| E138 | A recover frame costs 6 ns and 0 B: 151–155 ns without it, 158–159 with it. | same as E137 |
| E139 | Splitting `vix.middleware` into packages saves a logger-only program 20 496 B (542 432 vs 562 928). | `v -prod -o <bin> main.v` |
| E140 | *(superseded by E174)* | — |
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
| E164 | Mapping the method in place saves 12 ns/req: 0.7165 → 0.7036 µs at one connection, 0.5376 → 0.5260 at 32 (+2.3%). | retired local compare harness (historical) |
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
| E175 | *(superseded by E183)* | — |
| E176 | The peer address costs 24 B of `RawRequest` — 336 → 360 B — and nothing in the hot path: `Ctx` 392 B, `Request` 264 B, `Response` 128 B unchanged. The adapter pays one `getpeername` per request and only when `Options.trusted_proxy` is set. | `v -prod run benchmarks/ctx.v` |
| E177 | The peer lookup through `net.peer_addr_from_socket_handle` costs 361 ns and the rendered literal 474 ns, against 340 ns for a whole request (E121); the same numbers hold under `-gc none`, so it is the call and not the collector. A per-request lookup therefore stays opt-in. | `v -prod run benchmarks/peer_addr.v` |
| E178 | `viper` parser: 37 B in 33 ns, 457 B head (10 headers) in 149 ns, 557 B head (21 headers) in 202 ns, all-inclusive; `fasthttp.decode_http_request` takes 40/505/744 ns on the same bytes (1.2x–3.7x slower). The C vector scan is 120 ns of the 457 B head. | `env VIX_BENCH=1 v -prod -stats test viper/parse_bench_test.v` |
| E181 | *(superseded by E182)* | — |
| E182 | `viper` sends a 4 MiB `File` body with `sendfile` at 7568 MiB/s on Linux aarch64 against 3550 MiB/s for chunked read/write (2.1x); on macOS arm64 loopback 712 vs 647 MiB/s, Unix socket pair 1783–1863 vs 834–1008. E181 was wrong: its reader polled before every read. | `env VIX_BENCH=1 v -prod -stats test viper/file_bench_test.v` (macOS arm64; Linux aarch64 in a Fedora 42 container with `-gc none`) |
| E183 | Cross-framework at `72a2982`, Linux arm64, pipelined µs/req on `/` and `/plugs`: `vfast_bare` 0.227/0.228, `viper_gc` 0.280/0.421, `go_fasthttp` 0.303/0.492, `vix_gc` 0.328/0.502, `viper_prealloc` 0.490/0.584, `vix_prealloc` 0.536/0.649, `veb_prealloc` 1.498/1.593, `veb_gc` 3.402/3.789; req/s `/`: `vfast_bare` 357 559, `viper_gc` 353 659, `vix_gc` 321 206, `go_fasthttp` 284 650. `viper` costs 15%/16% less than `fast` on `/` and `/plugs`; pipelined rows repeat E175 within 0.4–3.7%, `veb_prealloc` p99 on `/plugs` fell 3 198 → 1 487 µs. | retired local compare harness (historical) |
| E184 | `App.serve_into` costs 76 ns/op with the deadline off against 96 ns/op with two clock reads and a panic middleware layer (21% less: ~17 ns clocks, 3 ns layer). The header-length fast path is neutral on macOS; Linux priced the removed folds at 14 ns. | `v -prod run benchmarks/dispatch.v` and `v -prod run benchmarks/ctx.v` (macOS arm64); Linux fold cost from the E183 comparison run |
| E185 | An empty response buffer grows with the first answer: 2000 keep-alive connections with one 2-byte `baseline11` answer cost 4 768 B/conn at a 1 KiB read buffer against 20 873 B/conn with a 16 KiB buffer reserved per connection (4.4x); at the old 64 KiB default 69 337 vs 85 484 B/conn. Throughput unchanged (26 525 vs 26 696 req/s). | `viper/conn_test.v`; RSS probe: 2000 sockets against the HttpArena vix app (`HttpArena/frameworks/vix/app.v`), `ps -o rss=`, macOS arm64 |
| E186 | The 4 KiB read buffer costs 7 815 B/conn for 2000 keep-alive connections with one 2-byte answer against 69 345 B/conn at 64 KiB (8.9x); the 1 KiB case of E185 is 4 768 B/conn. Throughput unchanged (26 633 vs 26 543 req/s); a 200 KiB body still uses the growth path. Go's `bufio.NewReader` also defaults to 4096 B, unlike V's `fasthttp` inline 64 KiB. | `viper/conn_test.v`; RSS probe of E185, macOS arm64 |
| E187 | A taken `viper` connection is a view, not a copy: 2000 keep-alive connections cost 7 569–7 586 B/conn against 7 840 with a per-connection `net.TcpConn` copy (285 B, 3.7%); the no-`ViperConn` ceiling is 7 594. Throughput unchanged (26 392–26 644 vs 26 581–26 656 req/s). | RSS probe of E185, macOS arm64; `viper/ws_test.v` and `viper/serve_test.v` drive the taken connection |
| E188 | A closure's environment is allocated where the closure is created, so a closure created in a `prealloc_scope` dies with it and the next scope on the thread reuses the memory (captured `111` returns `222`); the transport's request arena is the same scope. | `v -prealloc -gc none run` on a 20-line two-scope probe, macOS arm64; consequence in D190 |
| E189 | A websocket or SSE stream that keeps request-arena memory reads freed memory after the next request: the ws test dies `SIGSEGV` in `Hub.finish`/`call_close`, SSE with invalid access in `Stream.send`. With the upgrade inside `prealloc_heap_begin`/`prealloc_heap_end` both pass 3/3. | `v -prealloc test plugin/ws/ plugin/sse/` on V 0.5.3 b75fac3, gcc 14.2.0, Linux amd64 in a container; kqueue refuses `-prealloc`, so the defect shows on Linux |
| E190 | The detach scope costs 1 ns on a non-detaching request (`serve_into` 73 vs 72 ns; accessor rows 246/203 vs 246/204, `-prealloc -prod`); a non-`-prealloc` build compiles it out (76–77 ns). A `defer` in `serve_into` cost 4 ns; the call lives in `finish`. | `v -prod run benchmarks/dispatch.v` and `v -prod -prealloc run benchmarks/dispatch.v`, macOS arm64, against the same file without the two lines |
| E191 | The detach scope costs 8 B of `Ctx`: 400 B against 392, `Request` 264 and `Response` 128 unchanged; the context is per worker, not per connection or request. | `conn_test.v` pins the size; `v -prod run benchmarks/ctx.v` reports it, macOS arm64 |
| E192 | *(numbers superseded by E193)* | — |
| E193 | `vix.jsondoc` owns every string and number, so `Doc.encode` reads no request bytes: parses the 4096-body corpus at 510 MB/s and parse/reorder/encode at 288 MB/s (558/304 before the copy, 518/274 old parser); `validate-json.py` 24/24, `check.sh` 19/19 with a database, 18/18 without. | `python3 <HttpArena>/scripts/json_bodies.py --ensure corpus/json; v -prod run benchmarks/jsondoc.v corpus/json`, macOS arm64; HttpArena `scripts/validate-json.py` and harness check (historical) |
| E194 | The transport `Date` line is within noise: `write_response` 29 ns/op vs `write_response_dated` 29 ns/op (200, one header, 12 B body, 1M iterations); the per-worker cache formats once per second and allocates nothing per response. | `env VIX_BENCH=1 v -prod -stats test adapter/kit/write_bench_test.v`, macOS arm64 |
| E195 | The reusable body buffer costs 48 B: `Response` 176 B (was 128), `Ctx` 448 B (was 400), `Body` 32, `Reply` 64, `Bytes` 1. | `v -prod run benchmarks/ctx.v`; `v test response_test.v ctx_test.v conn_test.v` (macOS arm64) |
| E196 | `Response.json` into the reused buffer: 117 ns/16.1 B for the small DTO against 151 ns/303.9 B via `json2.encode`; 6.93–7.04 µs/23.6 B for the 50-item page against 8.10 µs/24 512.6 B; the residual 16–24 B is the harness. | `v -prod run benchmarks/response_body.v`, macOS arm64, second pass |
| E197 | `Response.html_bytes` renders the 96 KB page in 13.4–14.2 µs/516 B against 18.2–21.3 µs/385 408 B for builder→string→`Response.html`; a prebuilt string is 1.1–1.6 µs/16 B. | same as E196 |
| E198 | The response serializer copies the raw header block as bytes instead of allocating a string: `write_response` 15 ns/op against 27 ns/op for one header and a 12 B body (1M iterations), and 0 B/op against 16 B/op over 1000 calls. | `env VIX_BENCH=1 v -prod -stats test adapter/kit/write_bench_test.v`; `v test adapter/kit/write_test.v -run-only test_write_response_reuses_the_header_block_without_allocating`, macOS arm64 |
| E199 | An absent request id allocates nothing: logger text 464 B/op against 480 B/op and logger JSON 672 B/op against 688 B/op; timing 232.8 vs 234.3 ns/op and 395.9 vs 400.1 ns/op (within noise), and 0 B against 16 368 B over 1000 calls. | `env VIX_BENCH=1 v -prod -stats test middleware/logger/logger_bench_test.v`; `v test middleware/logger/logger_test.v -run-only test_an_absent_request_id_allocates_nothing`, macOS arm64 |
| E200 | gzip compresses a `Text` body without copying it: 24 352 ns/op and 72 351 B/op against 25 718 ns/op and 76 479 B/op for a 4 KiB body (5 000 requests, second pass), saving 4 128 B/op. | `env VIX_BENCH=1 v -prod -stats test middleware/gzip/gzip_bench_test.v`; `v test middleware/gzip/gzip_test.v -run-only test_gzip_does_not_copy_a_text_body`, macOS arm64 |
| E201 | HTML render over loopback (`viper`, pipelined 16, one worker), 25 714 and 102 534 B pages, second pass: GC `html` 22.6/78.6 µs CPU and 102 617/409 936 B/req (30.7k/9.25k req/s), `html_bytes` 7.6/27.4 µs CPU and 0 B/req (88.0k/30.2k req/s); `-prealloc` `html` 10.1/52.5 µs CPU (72.7k/15.9k req/s), `html_bytes` 7.7/27.7 µs CPU (84.2k/30.2k req/s); RSS 3.1–3.2 MB against 4.3–4.9 MB. | `v -prod run benchmarks/html_render.v` and `v -prod -prealloc run benchmarks/html_render.v`, Fedora 42 container arm64 |
| E202 | GC body-buffer retention cap, same benchmark: `--body-buffer-max 32768` keeps the 25 714 B page at 7.6 µs CPU and 0 B/req (cap 32 768), while the 102 534 B page drops its buffer each request, allocating 131 121 B/req and costing 51.5 µs CPU (14.4k req/s) against 27.4 µs and 0 B/req. | `v -prod run benchmarks/html_render.v -- --body-buffer-max 32768`, Fedora 42 container arm64 |
| E203 | The WebSocket echo path allocates nothing per frame under `-prealloc`: the second 16 000-frame half of the echo test grows RSS by less than 4 MB, where the old path leaked about 700 B per frame (`bytestr`, `write_text`, `frame_bytes`, sliced `pending` and `os.fd_read` in the wake drain); the 5 s echo harness held 12 080 KB at 241 032 rps against 6 072 KB at 244 753 rps for GC. | `v -prealloc test viper/prealloc_test.v -run-only test_echo_frames_do_not_grow_rss`, Fedora 42 container arm64; echo harness on the HttpArena vix app (`HttpArena/frameworks/vix/app.v`) |
| E204 | Hub connection churn under `-prealloc` (300 sequential 4 KiB echo connections after 20 warm-up): RSS grows 1 536 KB in the GC build and 128 KB in the `-gc none` build; the hub maps, `Client`, its buffers and the connection watch state are heap-owned and released when the connection finishes. | `v test hub/prealloc_test.v`; `v -gc none -prealloc test hub/prealloc_test.v`, macOS arm64 |
| E205 | WebSocket connection churn under `-prealloc` (300 sequential handshakes, one echo frame and close after 20 warm-up): RSS grows 2 288 KB in the GC build and 688 KB in the `-gc none` build, where the per-connection `viper` accept closure, `Ws` attach/handler closures and detached `LoopConn` used to accumulate. | `v -prealloc test viper/prealloc_test.v -run-only test_ws_connection_churn_keeps_rss_flat`; `v -gc none -prealloc test viper/prealloc_test.v -run-only test_ws_connection_churn_keeps_rss_flat`, macOS arm64 |
| E206 | An interface parameter boxes the value on every call and `string.str()` clones the body: an interface-typed `Response.text` made the gzip text-body test allocate 3 888 656 B against 3 858 176 B for the bytes body over 100 requests; the generic `text[T](s T)` with the `string` fast path passes the same check with no extra allocation. | `v test middleware/gzip/gzip_test.v -run-only test_gzip_does_not_copy_a_text_body` |
| E207 | Temporary header views remove the echo copies: CORS echoed origin 178.0 → 170–174 ns/op and 64 → 32 B/op (~5.6 → 5.75–5.9 M req/s), granted preflight 446.3 → 441–446 ns/op and 48 → 32 B/op; an inbound request id 302.6 → 298–304 ns/op and 672 → 608 B/op. | `env VIX_BENCH=1 v -prod -stats test middleware/cors/cors_bench_test.v`; `env VIX_BENCH=1 v -prod -stats test middleware/request_id/request_id_bench_test.v`, macOS arm64, second pass |
| E208 | gzip scans response headers in place: a 4 KiB text response with explicit `Content-Type` and `Vary` costs 471 → 368–377 ns/op and 775 → 551–554 B/op (~2.12 → 2.65–2.72 M req/s), while the no-explicit-header compressed path stays within noise at 72 416/72 417 B/op. | `env VIX_BENCH=1 v -prod -stats test middleware/gzip/gzip_bench_test.v`, macOS arm64, second pass |
| E209 | Local gcannon baseline on a 4-vCPU Fedora 42 arm64 container (gcannon 0.16.1; rootless Podman needs `--privileged`, and its 8 MiB memlock limit caps gcannon at 16 threads), server `tmp/baseline_app.v` built with `v -prod` and run with `WORKERS=4 MAX_CONNS=8192`, 5 s measured, 3-run medians, 0 errors/reconnects: GET `/baseline11` with `get.raw` at 256 conns/4 threads 472 789 rps (p50 275 us, p99 4 359 us); POST with `post_cl.raw` 474 882 rps (p50 271 us, p99 4 370 us); `/pipeline` at 64 conns/4 threads with pipeline 32 4 319 313 rps (p50 347 us, p99 3 079 us); fixed rate 10 000 at 64 conns/4 threads 10 000 rps (p50 94 us, p99 170 us); GET at 4096 conns/16 threads 342 094 rps (p50 9 429 us, p99 20 800 us); mixed GET+POST+chunked at 4096 conns/16 threads 340 569 rps (p50 11 200 us, p99 21 100 us). The PR #2146 `baseline-4096` 893 879 rps is on a 64-thread arena host (E209 is not board-comparable). | `podman run --rm --privileged --ulimit memlock=-1:-1 --pod vix-gcannon -v "<HttpArena>/requests:/raw:ro" localhost/gcannon:latest http://127.0.0.1:18080 --raw /raw/get.raw -c 256 -t 4 -d 5s -p 1 --json` (raw variants: `--raw /raw/post_cl.raw`, `--raw /raw/get.raw,/raw/post_cl.raw,/raw/post_chunked.raw`, URL `/pipeline` with `-p 32`, `--rate 10000`, `-c 4096 -t 16`); raw JSON in `tmp/gcannon_compare/` |
| E210 | Strict integer accessors parse raw query/path bytes in one pass and allocate nothing: `GET /baseline11` with `query_i32` and a direct `body_buf` answer is 0 B/op in dispatch; `query_i32` hit 33.8 ns/op and 0.0 B/op, `query_i64` hit 33.4 ns/op and 0.0 B/op, `param_i32` hit 5.9 ns/op and 0.0 B/op (`query_i32` miss still allocates the 400 error message, 176.1 B/op). gcannon after vs E209 on the same 4-vCPU Fedora container, 5 s, 3-run medians, 0 errors: GET 256 conns/4 threads 472 789 → 488 702 rps (+3.4%), POST `post_cl.raw` 474 882 → 488 187 (+2.8%), pipeline 32 4 319 313 → 4 393 980 (+1.7%, control), rate 10 000 10 000 → 10 000, GET 4096 conns/16 threads 342 094 → 357 696 (+4.6%), mixed 4096 conns/16 threads 340 569 → 344 022 (+1.0%). Signed overflow is now rejected as malformed instead of V `strconv.parse_int` clamping it (`2147483648` was 2147483647). | `v -prod run benchmarks/dispatch.v`; `env VIX_BENCH=1 v -prod -stats test query_bench_test.v`; gcannon commands from E209 with raw JSON in `tmp/gcannon_after/` |
| E211 | Unsigned and float typed accessors complete the set with the same raw-byte fast path: `query_u32`, `query_u64`, `query_f32`, `query_f64`, `param_u32`, `param_u64`, `param_f32`, `param_f64`, `form_u32`, `form_u64`, `form_f32`, `form_f64`. All reject missing, empty, malformed and out-of-range values with the 400 of D171; unsigned values reject signs; floats use strict `strconv.atof64`, reject underscores, non-finite values and f32 overflow. `query_u32` hit 33.6 ns/op and 0.0 B/op, `query_u64` hit 33.4 ns/op and 0.0 B/op, `query_f32` hit 98.5 ns/op and 0.0 B/op, `query_f64` hit 97.9 ns/op and 0.0 B/op. | `env VIX_BENCH=1 v -prod -stats test query_bench_test.v`; `v test ctx_test.v form_test.v` |
| E212 | P0 closeout on a 4-vCPU Fedora 42 arm64 container (gcannon 0.16.1, `--privileged`, 5 s, 3-run medians, 0 errors; `tmp/baseline_app.v`, `WORKERS=4 MAX_CONNS=8192`): GET `/baseline11` 256 conns/4 threads 508 514 rps (p50 241 us, p99 4 272 us), POST `post_cl.raw` 494 566 (p50 256, p99 4 338), POST `post_chunked.raw` 485 799 (p50 269, p99 4 207), limited 4096 conns/16 threads `-r 10` 194 350 (p50 11 800, p99 68 100), GET 4096/16 350 021 (p50 10 900, p99 25 100), mixed 4096/16 342 205 (p50 10 700, p99 24 600), rate 10 000 10 000 (p50 95, p99 171). Dispatch allocation: GET baseline 0 B/op, POST with `body_i64` 0 B/op buffered and 16 B/op streamed, 32 B/op buffered with `body_str`. Transport/dispatch separation: `serve_into` best 75 ns/op, `GET /ping` 0 B/op, fresh `Ctx` read 265 ns/op / 544 B/op (217 ns/op / 144 B/op seeded); `ctx.v` reset 4 ns, param hit 9/16 ns, header append 20/15 ns. | `v -prod run benchmarks/dispatch.v`; `v -prod run benchmarks/ctx.v`; `tmp/run_gcannon_p0.sh`; gcannon commands from E209 plus `--raw /raw/post_chunked.raw`, `-r 10`, raw JSON in `tmp/gcannon_p0/` |
| E213 | gzip reuses the per-request DEFLATE compressor and frames into the response buffer: a 4 KiB text body is 17 886–18 620 ns/op and 3 007–3 008 B/op (second pass), against 21 689 ns/op and 72 415 B/op for the one-shot compressor; the residual ~3 KB/op is `deflate.Compressor.compress_raw`'s fresh output buffer in V 0.5.3. | `env VIX_BENCH=1 v -prod -stats test middleware/gzip/gzip_bench_test.v`, macOS arm64, second pass |
| E214 | gzip levels on the 4 KiB text body: level 1 14 785–14 874 ns/op / 332 B, level 6 17 924–17 935 ns/op / 326 B, level 9 17 942–17 956 ns/op / 326 B; on a 7 677 B compact 50-item dataset one-off run: level 1 34.0 µs / 1 593 B, level 6 49.2 µs / 1 296 B, level 9 68.0 µs / 1 282 B, so level 6 wins when the compressed size is squared (~4% over level 1, ~26% over level 9) and remains the default. | `env VIX_BENCH=1 v -prod -stats test middleware/gzip/gzip_bench_test.v`; dataset row from `tmp/level_bench_json.v` on macOS arm64 |
| E215 | Middleware benchmark after middleware factories: 0 ns no middleware, 9 ns/op three precomposed layers, 781 ns/op and 86.8x when the chain is rebuilt per request through `compose_layers`. | `v -prod run benchmarks/middleware.v`, macOS arm64 |
| E216 | After shared `viper`/hub loops and loop-owned WebSocket writes: `ctx.v` reports `sizeof(Ctx) = 448 B`, `sizeof(Request) = 264 B`, `sizeof(Response) = 176 B`, `sizeof(Reply) = 64 B`, `&Ctx{}` 93 ns/op, `reset()` 4 ns/op, `param()` hit 8/15 ns and header append 20/23 ns; a 5 s `hub_soak` (1 000 subscribers, 5 publishes/s) delivered 25 000 events with p99 127.88 µs (was 207.33 µs before this change), loop CPU 50.5 %/24.5 %, RSS flat at 13 520 KB. `-prealloc` WebSocket churn and large-frame tests pass with the shared loops. Board-host `echo-ws*` numbers remain unmeasured. | `v -prod run benchmarks/ctx.v`; `v -prod run benchmarks/hub_soak.v -- --connections 1000 --seconds 5 --rate 5`; `v -prealloc test viper/prealloc_test.v`, macOS arm64 |
| E217 | After the prepare hook, live-close cleanup and shared publish copy: `-prealloc` hub tests pass (6/6); a 5 s `hub_soak` (1 000 subscribers, 5 publishes/s) delivered 25 000 events with p99 83.75 µs (was 127.88 µs), loop CPU 48.5 %/24.0 %, RSS 13 520 -> 13 536 KB. | `v -prealloc test hub/`; `v -prod run benchmarks/hub_soak.v -- --connections 1000 --seconds 5 --rate 5`, macOS arm64 |
| E218 | After topic ownership, the WebSocket fragment budget, the lock-free loop output queue and the GC-visible route closure: `-prealloc test hub/` passes 6/6; `v test plugin/ws/ viper/` passes 11/11; the `-prealloc` WebSocket churn test passes; `ctx.v` reports `sizeof(Ctx) = 448 B`, `sizeof(Request) = 264 B`, `sizeof(Response) = 176 B`, `sizeof(Reply) = 64 B`, `&Ctx{}` 79 ns/op, `reset()` 4 ns/op; two 5 s `hub_soak` runs (1 000 subscribers, 5 publishes/s) delivered 25 000 events with p50 38.04/34.46 µs and p99 3197.92/61.00 µs (one outlier run), loop CPU 70.7/74.5 %, RSS 13 824-13 856 KB. Board-host `echo-ws*` numbers remain unmeasured. | `v -prealloc test hub/`; `v test plugin/ws/ viper/`; `v -prealloc test viper/prealloc_test.v`; `v -prod run benchmarks/ctx.v`; `v -prod run benchmarks/hub_soak.v -- --connections 1000 --seconds 5 --rate 5`, macOS arm64 |
| E219 | `hub_max_events` 256 vs 512 on podman-machine-default, Fedora 42 arm64 container (4 CPUs), V 0.5.3 9679859, gcc 15.2.1, `/opt/v/v -prod` in `localhost/vbench-fedora:latest`; source temporarily switched between 256 and 512 and restored to 256. `benchmarks/sse.v` (1000 streams on one loop, 100 publishes, 5 alternating runs): delivery p50 median 1747.59 vs 1754.46 us, p99 median 6487.80 vs 6361.78 us, publish p50 median 4292 vs 4417 ns. `benchmarks/hub_soak.v --connections 1000 --seconds 3 --rate 50` (one run each): 49 978 vs 49 996 events/s, loop CPU 129.1 vs 129.5 %, publish p50 29.17 vs 31.29 us. Synthetic preloaded-readable-socket run (1000 connections, 20 alternating runs): loop drain median 1212.69 vs 1171.42 us, total median 1536.09 vs 1478.11 us, ranges overlapped (763-1663 vs 761-2109 us). 512 gives at most a small worst-case batch gain and no measurable gain in the hub fan-out workloads, so 256 stays. | `podman run --rm -v "$PWD:/work" -w /work localhost/vbench-fedora:latest bash -lc '/opt/v/v -prod -o tmp/bench_sse_256 benchmarks/sse.v'` (then 512); `./tmp/bench_sse_256` and `_512`; `./tmp/bench_hub_soak_256 --connections 1000 --seconds 3 --rate 50` and `_512`; synthetic `tmp/events_preload.v` (removed after the run) |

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
| D7 | *(the type shape is superseded by D213)* Middleware is tower/Rack style: `fn (Handler) Handler`, order = call order, `before` as sugar. | E7, E13 |
| D8 | *(partly superseded by D62; the `Ctx` field is amended by D95)* Two tiers: dependencies in one dedicated `voidptr` field with `ctx.app[T]()`, request-scoped values in a lazily allocated `[]StateKV`; params are `[]ParamKV`, never maps. | E12, E32, E33, E44, E59 |
| D9 | *(middleware half superseded by D107; the directory clause by D75; the submodule list gains `url/` in D103)* Sources at the repository root, one module, optional parts as submodules; dependency direction always inward. | E9, E78 |
| D10 | Router: `{id}` and `{*path}`, match on the raw percent-encoded path, static > param > wildcard regardless of registration order, 405 with `Allow`, strict trailing slash, case-sensitive, host filter reserved. | braces are illegal unencoded, so they are unambiguous; specificity priority is order-independent |
| D11 | No hard dependency on `veb`. | D1 |
| D12 | *(superseded by D25)* | |
| D13 | *(superseded by D92)* | |
| D14 | *(amended by D66, D80, D113)* Errors: `HttpError{status, code, kind, message}`, `Accept` negotiation (problem+json, HTML, text), dev shows the message and prod the code, custom `error_handler`/`on_status`, anything else is a 500. | author |
| D15 | *(superseded by D168)* | |
| D16 | The in-process client is the primary test layer; socket tests only for adapters and wire behaviour. | E18 |
| D17 | `Ctx` is per-request and never shared; `App` is thread-safe or read-only after startup; no globals, no hidden pool; correctness never depends on pooling. | E19 |
| D18 | *(the `reuse_ctx` knob is removed by D93)* `Ctx.reset()` is core API and reuse is opt-in; correctness must not depend on either mode. | E19, R2 |
| D19 | Bootstrap is code plus environment override (`VIX_ADDR`, `VIX_ENV`, `VIX_WORKERS`, `VIX_REUSE_CTX`, `VIX_SHUTDOWN_TIMEOUT`); no config file. | author |
| D20 | *(superseded by D143)* | |
| D21 | "Done" = code + tests + README + examples + `v doc` on every public symbol + benchmarks + CI. | author |
| D22 | *(superseded by D92)* | |
| D23 | *(superseded by D92)* | |
| D24 | *(the serializer clause is superseded by D83; the v0.2 clause by D200)* Adapter #1 is `fasthttp`; TLS is terminated by a proxy, `nethttp` arrives in v0.2. | the only single adapter with SSE and files |
| D25 | Manual parsing is the documented default; `extract` is dropped from v0.1. | author; 15 vs 50–65 ns |
| D26 | Middleware at four levels — global, pipeline, group, route — in that order, unwinding in reverse. | author |
| D27 | Controllers are plain `@[heap]` structs with `&self` methods, registered explicitly; no base class, no attributes. | E5, E76 |
| D28 | *(superseded by D57 for `after`)* `before`/`after` are sugar over middleware. | |
| D29 | *(the `Ctx` field is amended by D95)* Dependencies live in `App` plus one dedicated `voidptr`; `Ctx[A]` generics are rejected. | E33 |
| D30 | Global state lives in the user's `App` struct; request-scoped values go in `ctx.state`. | E32, E33 |
| D31 | Conn-in/conn-out is rejected: handlers return a response, so answering is a compile-time obligation. | E34, E35 |
| D32 | Custom attributes are used for exactly one thing: DTO validation. | E36, E39 |
| D33 | *(the v0.2 clause is superseded by D200)* `validate` moves to v0.2; v0.1 ships `Request.json[T]` only. | scope |
| D34 | *(superseded by D92)* | |
| D35 | *(the v0.2 clause is superseded by D200)* No OpenAPI in v0.1 and no attribute-based schemas ever; v0.2 ships a typed builder. | E37, E39 |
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
| D46 | *(superseded by D93)* | |
| D47 | Borrowed data in `Ctx` is private; handlers see copying accessors only. | V has no lifetimes |
| D48 | GC is a first-class test target: a soak with a bounded heap and a bounded p99, won by allocation rate ≈ 0. | E73 |
| D49 | `App` keeps the user's app alive with a closure anchor; the docs require `@[heap]` on it. | E71 |
| D50 | *(the v0.2 clause is superseded by D200)* The flat edge-list router is deferred to v0.2; `Node` internals stay behind functions. | E72 |
| D51 | Copy-by-default: borrowed data never leaves `Ctx`; accessors copy once and cache. | V has neither lifetimes nor refcounted slices |
| D52 | *(superseded by D92)* | |
| D53 | `ctx.state` carries a runtime type tag; keys are namespaced by convention. | E70 |
| D54 | TLS is out of scope for v0.1; the docs say "behind a TLS-terminating proxy". | author |
| D55 | `around` middleware is the primary form and `before` is sugar; `after` cannot see a handler error. | E-demo: a `with_tx` middleware cannot be a `before`+`after` pair |
| D56 | Copy-on-access is the default, with `raw_body()`/`raw_header()` as a documented escape hatch. | E77 |
| D57 | *(the raw `Middleware` clause is superseded by D213)* `vix.after` is removed, `vix.before` stays; post-processing is a raw `Middleware`. | `after` promises a rollback it cannot do |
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
| D77 | *(superseded by D82)* | |
| D78 | Graceful shutdown is `App.stop()`, an atomic flag the dispatcher reads and a bounded wait; the signal handler only raises an atomic flag and writes one byte to a pipe, and a watcher blocked on that pipe calls `stop`. | a signal context allows neither allocation nor a lock (E109), and a blocking wait costs no timer |
| D79 | *(superseded by D92)* | |
| D80 | *(superseded by D92)* | |
| D81 | *(reuse_ctx clause superseded by D93; writer superseded by D83)* The adapter copies nothing into `RawRequest` and reuses one per worker. | |
| D82 | There is one request-body limit per application; per-route body limits are removed. | the dispatcher's check runs after the transport buffered, so a per-route limit protects nothing |
| D83 | *(amended by D92; shared by D152)* The adapter owns the HTTP/1.1 serializer: one sizing pass, one `vmemcpy` pass, one real `Content-Length`, transport headers from a handler dropped, `204`/`304` bodyless, `HEAD` without a body. | E41, E112; two lengths or a length beside a chunked framing is a smuggling pair |
| D84 | *(builders amended by D92; the writer is `io.Writer` by D125)* A `Stream` body carries a producer and the writer is an interface the adapter implements. | one function pointer, no `flush` |
| D85 | *(signatures amended by D92; the slot clause by D116)* The adapter writes `File` with sendfile, `Stream` chunked over a takeover, and strips a `HEAD` body; a producer that fails closes the connection without the terminator. | E23; a missing terminator is the only signal a body was cut |
| D86 | *(superseded by D100)* | |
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
| D105 | *(the chain element clause is superseded by D213)* The chain element is `Middleware` and the per-request scratch is `scratch`. | the Go canon; `worker` was wrong twice over |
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
| D171 | *(accessor names superseded by D208)* A typed accessor (`query_int`, `param_int`, `param_i64`, `form_int`) answers a missing, empty or malformed client value with a `400` (`invalid_query`, `invalid_path`, `invalid_form`), not a `500`. | the value comes from the client, so a `500` blames the server for a typo |
| D172 | `Options.trusted_proxy` is a CIDR list compiled once by `configure`; a peer outside it is the client and its forwarding headers are ignored. A malformed entry fails `run` and leaves the list empty until then, so the failure closes the door instead of opening it. | anyone can write `X-Forwarded-For`; the list is what makes the header a fact |
| D173 | `Request.client_ip()` answers the peer, the first untrusted hop of the forwarded chain, `X-Real-IP`, or `none` when the request has no peer at all. | an in-process request never crossed a socket, and an empty string is a value a caller would log |
| D174 | The peer address reaches the core through `RawRequest.remote_addr`, and an adapter fills it only when `trusted_proxy` is set. | the lookup is a `getpeername` syscall (E176); the default deployment pays nothing for a setting it does not use |
| D175 | Both event-stream helpers write `X-Accel-Buffering: no`, and a caller that supplies the header itself is refused. | nginx buffers a stream by default and turns it into one burst; every other proxy ignores the header |
| D176 | *(name, location and adapter seam superseded by D178)* The own transport is a hand-written parser into `RawRequest` subslices, one accept loop with `Options.workers` on the phase-9 loop, and `Body.File` sendfile; TLS and HTTP/2 stay separate adapters over `serve_into`. | `fasthttp` lacks chunked decoding (E116), sends files only from offset 0, refuses `-prealloc` on kqueue (R10) and has a BSD race (E111) |
| D177 | An adapter fills `RawRequest.remote_addr` whenever the peer is cheap to obtain — once per connection, as the own transport does on accept — and asks the kernel per request only on demand (`Options.trusted_proxy`). The logger reads the address on every request, so the field is not tied to one setting. | a per-request lookup costs more than the request it decorates (E177), so the rule has to describe the cheap path rather than the only path |
| D178 | *(the transport-shape clause is superseded by D198)* The framework's own HTTP/1.1 server is `viper` (`vix.viper`), owning the transport and its settings. Its parser fills `RawRequest` from read-buffer subslices in one pass, decodes chunked bodies in place under `max_body_size`, and refuses bare LF, folded lines, whitespace before a colon, and `Content-Length` with `Transfer-Encoding` before the chain. | `fasthttp` lacks chunked decoding (E116), streams files only from 0, refuses `-prealloc` on kqueue (R10) and has a BSD race (E111); parser costs 191 ns per 457 B head with strict framing (E178) |
| D179 | The request-head scan is C in `viper/scan.h`: 16 bytes at a time with SSE2/NEON, a byte fallback, state passed and returned by value, refusal reason returned as a code; chunked decoding, body and interface stay in V. | the head touches every byte and per-byte bounds checks are what V costs (E178); `mut`/`!` receivers would copy state to the heap (`malloc` per request) |
| D180 | `hub` exposes its watch seam (`Watch`, `EventFn`, `TimerFn`, `watch`, `unwatch`, `add_timer`, `now`) so a transport drives connections on the application's loop. Callbacks run on the loop thread and must not block; registrations use caller ids; timers cannot be cancelled and look the registration up. | the phase-9 loop already multiplexes descriptors, timers and wake; a second epoll/kqueue in `viper` duplicates it |
| D181 | *(superseded by D182)* | E181 |
| D182 | A `File` body is copied by the kernel where available (`sendfile` on Linux/macOS via `viper/sendfile.h`), otherwise chunked read/write; a socket that stops mid-copy resumes where it left off so no byte is sent twice. The kernel path is 2.1x on Linux (E182). | E182; E181 was invalid because its reader polled before every read |
| D183 | `viper` serves each request inside one `prealloc_scope` arena owned by the loop: open before the handler, left before anything reaches the connection buffer, freed after the write; the reused context drops arena-owned slices. A stream keeps the scope until the body is out; an arena-owned `File` path is copied into the worker buffer before open. | primitives measured by the adapter (E121, E175); connection buffer and worker scratch outlive the request and must not grow inside it (E115); a retained scope pointer would append into reclaimed memory |
| D184 | A taken `viper` connection is a `hub.Conn` exposing `fd()`, so `detach`ed connections attach to a hub loop and `plugin/ws` works on `viper`; the worker unwatches the descriptor before returning. | the hub watches by descriptor number (D137); a taken connection without one was refused by `ws.new` after `101` |
| D185 | `Limits.request_timeout` is off by default: zero means no deadline, unlike other limits. The deadline only feeds `remaining()` and turns a late response into 504; a transport may pass its clock reading in `RawRequest.now` (`time.sys_mono_now` ns), otherwise the core reads it. The panic frame is one defer in `serve_into`, not a middleware; a user recover via `App.use` still catches first. | two clock reads were 17 ns of 96 ns `serve_into` without a deadline (E184); the in-process client reuses `RawRequest` |
| D186 | `App.run` waits for a shutdown another goroutine started, bounded by `shutdown_timeout`, before returning: `run` returning ends `main`, and cutting the drain short skips in-flight requests and detached closes, and under `-prealloc` frees the transport arena while `stop` reads it. The wait is the one `settle` makes; a `stop` before `run` is not waited for again. | with a 400 ms in-flight handler and SIGTERM on macOS arm64 `-prealloc`, the old build exited in 4 ms without a response and `Server.shutdown` segfaulted in 5–6 of 12 runs; with the wait 0 of 12 crashed (GC and `-gc none` without prealloc never crashed) |
| D187 | A `viper` connection starts with its read buffer and no response buffer; the response buffer grows with answers. `Options.write_buffer` is the backpressure threshold, not a per-connection reservation; grown capacity stays with the connection. | a fixed buffer is 16 GB for a million idle connections while the profile answer is 60 B; removing it is 4.4x less per connection with unchanged throughput (E185), pinned by `viper/conn_test.v` |
| D188 | A `viper` read buffer starts at 4 KiB (Go `bufio.NewReader` default) and grows to header/body ceilings; grown capacity stays with the connection. A caller-set `read_buffer` wins. | 4 KiB is 7 815 against 69 345 B/conn at 64 KiB (E186) with unchanged throughput; the old `fasthttp` inline 64 KiB buffer is the counter-example |
| D189 | A taken `viper` connection is a view: `ViperConn` holds a pointer to the accepted `net` connection and lives inline, so no allocation or second socket struct. Accepted sockets are non-blocking; a taken connection's `read` uses `net`'s 30 s timeout, while the transport uses raw `recv`/`send`. | a copy was 232 B `net.TcpConn` plus a second `fcntl` per accept and 285 B RSS per connection (E187); one descriptor needs one `TcpConn`, and the handler must know it is non-blocking |
| D191 | A detached request allocates on the ordinary heap from `Ctx.detach` on: `detach` opens a private heap scope, `App.finish` closes it before the transport frees the arena, and the panic path closes it before rendering the error. Everything kept after upgrade (ws snapshot, connection, buffers, writer, decoder, loop closure) is built after detach; values built before are arena-owned, so ws copies the negotiated subprotocol and sse copies its topic list. | without it the upgrade reads the next request's memory: ws `SIGSEGV` in close and SSE invalid access in `send` (E189); same rule as D190, owned by the framework |

| D190 | A closure that outlives its request is built outside the request arena, between `prealloc_heap_begin`/`prealloc_heap_end`; `hub.post` is the case because its loop runs the closure after the handler returns. The rule is on the caller and in the doc comment. | the HttpArena vix harness `/delay` queues one closure per request; without the heap scope it attached one descriptor twice and died with `SIGBUS` (5/5 runs failed); with it 60 runs and 5 `check.sh` runs were clean under `-prealloc -gc none` (E188) |
| D192 | *(superseded by D193)* | E192 |
| D193 | Dynamic JSON documents stay in `vix.jsondoc` and own every value: `parse` copies each string (decoded when escaped) and each number's text into its own buffer; `Value.kind/len/at/key/value/swap` read/edit, `Doc.encode` writes without reading input bytes. | the arena's tuned JSON rule forbids splicing request text and requires a parsed data structure; owned copy keeps `validate-json.py` 24/24 and 510/288 MB/s (E193) |
| D194 | `vix.html_escape` escapes `&`, `<`, `>`, `"`, `'` in one scan, uses `&#34;`/`&#39;`, and returns input unchanged when clean. | one implementation for error pages and HTML handlers; single scan and no-copy clean path beat a double-pass stdlib helper |
| D195 | *(the body-shape clause is amended by D199)* `vix.middleware.gzip` compresses eligible in-memory bodies ≥256 B with a compressible content type (`text/*`, JSON, JS, XML, SVG) when `Accept-Encoding` allows gzip, honours q-values and `x-gzip`, sets `Content-Encoding: gzip` and adds `Vary: Accept-Encoding` to compressible responses; skips already-encoded, binary, file, stream and bodyless responses. It allocates nothing for `Accept-Encoding` parsing and keeps no copy. | the arena's `json-comp` rule requires built-in response compression; one middleware serves the profile and applications while keeping the no-cache rule |
| D196 | `vix.jsondoc` is the standard dynamic JSON document model: import it, read `Request.body_str`, parse with `jsondoc.parse`, edit `Value`s, respond with `Doc.encode`; the root does not import it. | the arena's `json` rule requires a framework document model; keeping it optional preserves the dependency-free core (D193) |
| D197 | *(the size clause is amended by D199)* The transport owns `Date`: each adapter writes one IMF-fixdate line from a per-worker `kit.DateCache` refreshed from the loop clock (`h.now()` in `viper`, system clock in `fast`) at most once per second; handler `Date` (`.date`) is ignored. `kit.Head` carries the line, `write_response_dated` writes it, `write_response` stays undated for in-process callers; pre-handler transport rejections are outside this path. Cache lives on the worker and line on stack. | RFC 9110 requires `Date`; transport already owns framing/lifetime (D83), and per-worker caching allocates nothing per response (E194) |
| D198 | `viper` implements `vix.Server` via `viper.new(opts)` and `app.run(viper.new(opts))`; `viper.serve` is removed. `viper.Options` keeps transport settings (buffers, connection limit, timeouts); `App.listen`/`configure` and env keep deployment settings; `App.run` owns signals, shutdown and hub loop for every transport. | one launch contract for adapters and the native server, no second entry point to drift; `viper.Server` already had the methods |
| D199 | In-memory bodies can be built in a reusable byte buffer: `Body.Bytes`, `Response.body_buf []u8`, `Response.json` via `json2.encode_append`, `bytes(produce)`/`html_bytes(produce)`; the serializer copies `Text`/`Bytes` in one pass, `snapshot` materializes `Bytes` as `Text`, gzip/logger/assets handle both, `kit.Worker` seeds/stores/detaches the buffer (arena-owned under `-prealloc`). The body is finished when the handler returns; direct socket writing is rejected for JSON/HTML (chunked framing, no `Content-Length`, holds a worker). | no intermediate string or per-response allocation on JSON/generated HTML (E195–E197); `Text` path unchanged, +48 B per `Response`/`Ctx` |
| D200 | The work recorded for v0.2 in D24, D33, D35 and D50 slips past 0.2.0: 0.2.0 ships the own HTTP/1.1 server, the JSON document module, gzip, the response buffer and the static route plugin, and the deferred items stay in the ROADMAP backlog. | release scope: the transport, the document model and the response buffer are the 0.2.0 release; the remaining items keep their place in the backlog without a version promise |
| D201 | The `fast` adapter buffers a ranged `File` body up to 64 KiB and streams a larger one directly to the socket with `Connection: close`, because `fasthttp` can sendfile only from offset zero and a buffered range otherwise allocates the requested length and can overflow `int`. | a single `Range: bytes=0-` must not turn a large file into a per-request allocation; `viper` already streams ranges with sendfile |
| D202 | A handler starts a graceful shutdown with `App.request_stop()`, which runs `stop()` on a goroutine of its own and returns immediately; `App.stop()` waits for in-flight requests and must be called from outside the request it drains. | a handler calling `stop()` is still counted in `inflight`, so the adapter shutdown and `settle` wait for the caller until `shutdown_timeout`; `test_request_stop_from_a_handler_returns_before_the_shutdown` |
| D203 | `Options.body_buffer_max` caps a GC-retained `Bytes` body buffer: `kit.Worker.store` drops the buffer when its capacity is above the limit after the response is built, so the current response still serializes from the context slice and the next request starts empty. Zero resolves to 256 KiB; a negative value fails `App.run`; under `-prealloc` the buffer is arena-owned and the limit does nothing. A producer that knows the size reserves it with `out.ensure_cap`, which needs no option and works per route. | E201/E202: unbounded peak capacity retained per connection or worker is a memory risk; E202 measures the cost of dropping a buffer over the limit; D199's arena-owned lifetime stays unchanged. |
| D204 | Hub and WebSocket keep per-connection buffers reusable and allocate nothing per frame: `Client` stores output in one byte buffer with a sent offset and a reusable write-length queue, `write_owned` copies into it like `write`, `Ws` builds frames into a reusable buffer, `write_text_bytes` sends caller-owned bytes, `feed` decodes an unmanaged view of `pending` so `delete_many` keeps capacity, and the wake pipe drains into a stack buffer. The hub itself, its maps and slices, `Client` and its buffers live on the ordinary heap so a GC build traces them and a no-GC build releases them when the connection finishes; `pending`, `frame_buf` and decoder fragments grow on the ordinary heap and release the old buffer, so a large frame leaves no outgrown buffer in the hub thread arena. | E203/E204: a detached connection lives on the hub loop outside request arenas, so a per-frame allocation is a permanent `-prealloc` leak; the old echo path grew RSS to 433 944 KB against 12 080 KB after the fix, and churn leaked the client and its buffers per connection. |
| D205 | Per-connection callbacks use plain functions and `Handler.data` instead of closures: `Client.data` starts from `Handler.data`, so `plugin/ws` attaches with module-level callbacks and a per-route attach queue that posts one persistent wake closure; `viper` hands accepted connections to a worker queue with one persistent wake closure per worker and recycles the `LoopConn` parser while the detached `ViperConn` view is heap-owned. `Ws` releases its buffers, request snapshot strings and itself after `on_close`. The `viper` worker, its connection map, free list and incoming queue, and the pooled `LoopConn` objects live on the ordinary heap so the GC traces their references to `ViperConn`, `net.TcpConn` and the scratch worker while connections are idle. `HubOpts.on_conn_close` lets `viper` release the detached `ViperConn` handle after the hub closes its descriptor, and the heap-scope helpers live in `vix.internal.heap`. | V 0.5.3 closure runtime retains every closure created until it is explicitly released, so one accept closure or five handler closures per connection leak their captured `Ws`/`TcpConn` and eventually exhaust memory under both GC and `-gc none`; an arena-owned `LoopConn` holding GC-heap objects would also be invisible to the collector; E205 measures the flat churn after removing them. |
| D206 | `Response.text` and `Response.html` accept any type with `str() string` and call `str()` themselves; the methods are generic over `T` so a value is not boxed into an interface on every call. A `string` argument is used as-is because `string.str()` clones it; every other type goes through `str()`. Other response methods keep `string` parameters. | a custom type that renders itself no longer needs an explicit `.str()` at every call site; an interface parameter allocates a box per call and `string.str()` copies the body (E206), while the generic form keeps the string path allocation-free |
| D207 | `query_i32`, `query_i64`, `param_i32` and `param_i64` parse raw query/path bytes in one pass without decoding or copying the value; `%XX` and query `+` are decoded on the fly, and missing digits, trailing bytes, underscores and signed overflow are rejected with the 400 of D171. | avoids one heap clone per integer accessor (E210: 0 B/op); V `strconv.parse_int` silently clamps signed overflow within u64 (`2147483648` → `2147483647`), so rejecting it is the strict, reliable behavior D171 already requires |
| D208 | Typed integer accessors spell their width: `query_i32`/`query_i64`, `param_i32`/`param_i64`, `form_i32`/`form_i64`; each returns the named type and rejects values outside its range. | V `int` is platform-sized (8 bytes on arm64), so `_int` with a 32-bit check was misleading; explicit names make the range and the return type agree across 32- and 64-bit targets (D171 behavior unchanged) |
| D209 | Typed accessors cover unsigned and floating-point values with explicit widths: `query_u32`/`query_u64`/`query_f32`/`query_f64`, `param_u32`/`param_u64`/`param_f32`/`param_f64`, `form_u32`/`form_u64`/`form_f32`/`form_f64`. Unsigned values reject signs; floats use strict finite decimal syntax through `strconv.atof64`, reject underscores, NaN/Infinity and f32 overflow. | completes typed parsing without forcing callers to decode and parse strings; all share the 400 contract of D171 and the zero-allocation query/path path (E211) |
| D210 | `form_str` returns one form field as a decoded string, mapping absent and empty to `''` and propagating body errors; `form_value` remains the strict lookup that distinguishes `none` from `some('')`. | gives the common one-field read the same shape as `query()`/`param()` without losing the strict API for callers that need absent vs empty |
| D211 | `Request.body_i64` parses the request body strictly as a signed 64-bit integer, trimming surrounding ASCII whitespace, consuming the body like `body_str` and returning `400 invalid_body` for an empty, malformed or overflowing body; a buffered body is parsed in place and a streamed one is scanned through a stack word under the same body limit and drain marks. | `/baseline11` POST sends a lone integer body (`post_cl.raw` and `post_chunked.raw`), so the accessor has a named consumer; it removes the body copy from the benchmark POST path without exposing borrowed adapter bytes or adding an unsigned/float family with no consumer (E212) |
| D212 | *(superseded by D213)* `vix.middleware.gzip` takes `mut app` and registers a per-request compressor scratch through `App.scratch`; `GzipOpts.level` selects DEFLATE 0..9 (default 6), and the compressed body is framed into `Response.body_buf` with the `Vary`/`Accept-Encoding` rules of D195 unchanged. The remaining allocation is `deflate.Compressor.compress_raw`'s output buffer in V 0.5.3; `VGZIP.md` tracks the upstream fix. | the one-shot compressor cost 72 KB/op (E200); reusing the DEFLATE tables drops it to 3 KB/op (E213), and the response buffer keeps the compressed body without a second copy; level 6 wins the dataset effective-score comparison (E214) |
| D213 | `Middleware` is a factory `fn (app &App) Layer`; `Layer` is the handler wrapper `fn (next Handler) Handler`. `App.use`, `Group.use`, `Router.pipeline` and route middleware call the factory once per installation at registration with the owning `App`, and `App`/`Group`/`Router` store the resolved layers, so factories never rerun per request or on a later `App.use` recomposition. A standalone `new_router()` has no `App`: stateless middleware wrapped with `vix.middleware(layer)` works there, while an app-aware factory requires an `App`-owned router and must reject a nil app. `vix.before` returns a `Middleware`, `compose(chain, app, h)` resolves a chain once, and `compose_layers(chain, h)` composes already resolved layers without an app. `gzip.new()` takes no app: it registers its scratch inside the factory, so `app.use(gzip.new())` and `g.use(gzip.new())` work at every level. | `App.scratch` registration needs `&App` before serving, but a middleware constructor has no app; passing the app through the factory removes the app argument from every middleware `new()` and gives per-app setup without a global pool (D65, D100) |
| D214 | A hub pool is a set of independent `hub.Hub` loops in one process, created by `hub.new_pool` (`HubOpts.workers`; zero means one per CPU, one keeps the single-loop path). Each loop owns its backend, wake pipe, timer heap, connection map and subscription map; there is no global state. `App.hub` returns a stable `&hub.Pool`, `HubOpts.workers` configures it, and `plugin/ws` and `plugin/sse` attach through the pool. A new connection takes the next loop round-robin and each loop keeps its own attach queue; client ids are allocated from one pool counter so `Client.id` stays unique across loops. `Pool.post` rotates over loops and passes the chosen loop to the callback, `Pool.publish` and a pooled loop's `Hub.publish` fan out to every loop, and per-connection timers stay on the connection's loop. `run`/`stop`/`close` drive all loops; shutdown drains and closes each loop's connections with its own close handshake. | the single loop capped every WebSocket connection in the process at one core; independent loops remove that ceiling without adding a second hub implementation, and unique ids keep application maps keyed by `Client.id` correct when connections span loops |
| D215 | *(refines D214; supersedes D204's `frame_buf` and copy-into-`pending` clauses)* `viper` shares the application's hub pool when `App.hub` created one: its workers are the pool's loops, run by the application's hub thread, so HTTP and WebSocket connections use the same event loops and there is no second set of worker threads. An `App.hub` pool created with zero workers is resized to the configured worker count before `App.run` starts it; `Pool.resize` refuses a running pool. `Ctx.serving_loop()` exposes the transport's loop through an opaque `RawRequest.loop` field (8 bytes), `ws.new(handler)` attaches a detached connection to that loop through `Hub.post_from_loop`, and `ws.new_on(pool, handler)` keeps the explicit round-robin pool attach for transports without a serving loop (`adapter/fast`, tests). Hub callbacks write through `Client.write_loop`/`write_loop_parts` and `close_loop`; the loop flushes those connections in the same turn (`Hub.flush_loop_writes`) instead of waking its pipe, and publish delivery uses the same loop-owned write path. WebSocket frames build their header on the stack and queue it with the payload, `Ws.feed` decodes complete frames directly from the read buffer and keeps only an incomplete tail, and `Ws.pending` starts at one byte instead of four kilobytes. `viper` stores its worker pointer through `Hub.set_transport` and releases detached connections through that hook instead of `HubOpts.on_conn_close`. `Ws` write methods are loop-thread only; a cross-thread send uses `ws.broadcast` or `Client.write`. | the previous pool ran up to `2 x nr_cpus` event-loop threads (HTTP workers plus hub loops) and moved every upgraded socket across threads through a wake pipe; keeping the socket on its serving loop removes the handoff, and loop-owned writes remove the per-frame wake-pipe syscall and extra loop turn. The transport hook keeps `HubOpts.on_conn_close` available to applications instead of letting `viper` overwrite it; E216 records the local measurement. |
| D216 | `HubPreparer` is the optional adapter hook `App.run` calls before starting the hub thread; `viper` implements `prepare` to bind its listener and create its workers there, installing each worker's transport on a shared hub loop while the loop is still idle, and `run` then starts owned loops and accepts. `Hub.close` releases every live `Client` and its buffers and drops pending publishes, matching `finish` under `-gc none` and `-prealloc`. `Pool.publish` copies the topic and payload once into a shared `Publish` with an atomic reference count (`PublishRef`); every loop receives the same bytes and the last loop to deliver frees the copy, while a standalone hub uses one reference. Publish queue growth runs in a heap scope. | closes the startup race between `App.run` starting shared loops and `viper` setting their transport, removes the shutdown leak with live connections, and makes a broadcast cost one copy instead of one copy per loop; E217 records the local result. |
| D217 | Hub and WebSocket memory ownership is explicit across threads and GC: topic strings are cloned once into `Client.topics`/`Hub.topics` and freed by `unsubscribe`, `unsubscribe_all`, `release_client` and `Hub.close` before their map entries are deleted; `Ws` shares a per-route, per-loop atomic fragment budget (`ws_held_max = 64 MiB`) and a delivered fragmented message clears the decoder view so the charge drops; `Client` keeps a loop-owned output queue (`loop_out`/`loop_writes`) beside the lock-protected external queue, with atomic byte/item counters and atomic state, so loop-thread writes and flushes take no mutex while cross-thread writes keep their lock and wake; `Ws.new` builds its route closure inside the heap scope so the Boehm collector sees `WsAttachQueue` and its shards. | the fragment budget bounds memory that per-connection `max_message` alone lets many connections pin; splitting the loop queue removes the client mutex from the echo path; keeping the route closure on the ordinary heap fixes a latent GC collection of the attach queue that extra heap buffers exposed in the `-prealloc` churn test; E218 records the local result. |
| D218 | `plugin/ws.WsHandler` is `@[params]`: its callbacks and options are passed as named arguments to `ws.new` and `ws.new_on` (`ws.new(on_message: ...)`, `ws.new_on(loop, on_message: ...)`), and a handler with no callbacks can be passed as `ws.new()` or `ws.new_on(loop)`; a `WsHandler{}` literal remains valid. | the handler is a bag of optional callbacks and limits, so repeating the struct type at every route was noise; named arguments are compiler-checked and match `HubOpts` and `Options`. |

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
| Ranged `File` body, flat edge list, per-route body limit, `pool.pending`, green threads, `nethttp`, TLS, HTTP/2 | deferred | see `ROADMAP.md` → *Backlog* |

---

## 5. Risks and known gaps

Severity: **H** can force an architectural change, **M** costs rework, **L** is an annoyance.
Every risk that was open during the build is closed here with its state at 0.2.0; a new one
starts a new row.

Closed: R1 (D54), R2 (D93, E75), R3 (the `unsafe` is two functions in `state.v`, and no V GC
mode moves an object), R5 (the DX story is pipelines, typed errors, the test client and
`ctx.*` sugar; manual parsing stays, D25), R6 (D158), G1 (D78), G2 (D76, E105), G3 (D106),
G4 (D85), G6 (D70, D88), G8 (D36). Moved to the backlog: R7, R8.

R4, the surface of "core only" (D5), is settled by measurement instead of a budget: 7373
lines at the repository root and 23 933 across every non-test source, in 21 submodules that
the root does not import. A program that imports `vix` links the root module and nothing else,
so D5 holds for the dependency graph; the line count is what the middleware a release has to
ship costs, and each package is an opt-in import.

| # | Risk | Sev | State at 0.2.0 |
| --- | --- | --- | --- |
| R9 | A future M:N scheduler breaks every per-thread assumption at once | H | open: D65 states the obligations, and `-prealloc` degrades to unsupported instead of corrupting |
| R10 | `-prealloc` is unsupported on the kqueue backend: the append handler gets a fresh `out` buffer per request that is never reclaimed (9.24 KB/req for a 2-byte response, 28.88 KB for 4 KB) | M | open for `fasthttp`: `fast.run` refuses the combination and the adapter's `-prealloc` tests are Linux-only; `viper` serves `-prealloc` in its own loop (D183) |
| G5 | `HEAD` is not routed to the `GET` route of the same path | L | open: a `HEAD` route is registered explicitly; the adapter half is D85 |
| G7 | Trailing-slash redirect defaults | L | open: an opt-in middleware, not a default |
| G9 | An around middleware cannot change the status of a started `Stream` | L | open: documented; the pre-header half is D79 |
| G10 | A library that lazily initialises a process-global inside a request allocates it in the arena, which `-prealloc` frees — `json2` does this for encode and decode (E117, D128) | M | open: a warmup call before the server starts; the fix belongs in `json2` |
