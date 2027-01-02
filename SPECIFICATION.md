# vix — Design Specification

Status: **0.6.0** · Created: 2026-06-06 · Updated: 2027-01-01

Single source of truth for vix: one row per binding decision (`D*`) and per useful measured fact
(`E*`). Nothing may contradict a row here. A new fact or decision is a new row with a new id; ids
are never reused. Superseded decisions and obsolete experiments are pruned from this document, and
the remaining ids stay stable (D282). The full argument behind a row lives in the commit that
added it.

---

## 1. Environment facts

| Fact | Value |
| --- | --- |
| Language | V 0.5.3, commit `40583ec9e` or newer |
| Layout | sources under `src/` (`module vix`, `base_url: 'src'`), subdirectories are submodules, `vix/alias.v` pins the import path to `@VMODROOT/src` (D290, E78, E103) |
| Dependencies | none: `v.mod dependencies: []` |
| Gate | `v make.vsh check` plus the example build (see `CONTRIBUTING.md`) |

### 1.1 Stdlib facts that hold decisions

- `net.http` has no streaming, no takeover and no sendfile; TLS and HTTP/2 live only there (E22).
- The `json` module is gone in 0.5.3; `json2` is the only JSON API (E14).
- `net.websocket` pulls `net.http`: +43 s of `-prod` build and +308 KB of binary (E166).
- `string.int()` is silently lossy; `strconv.parse_int` is the only parser (E11).
- `vlib/mime/multipart` copies every part, returns no error and has no limit (D127).
- `vlib/builtin/prealloc.c.v` exposes the arena API, but vix rejects `-prealloc` at compile time
  (D234, E85).

### 1.2 Measured facts

`Command` is the shortest reproduction; `throwaway` is a scratch module outside the repository.
Historical ids referenced by older notes: `E121 → E177`, `E181 → E182`, `E143/E169/E191/E232 →
E286`.

| ID | Fact | Command |
| --- | --- | --- |
| E2 | A generic anon fn inside a generic fn is written `fn [captures] [T](...)`, not `fn [T, captures](...)`. | throwaway |
| E4 | A bound method value with a `mut` receiver cannot escape its call site. | throwaway |
| E5 | A `&self` method value escapes only if the receiver type is `@[heap]`. | throwaway |
| E8 | `@[params]` structs give named arguments. | throwaway |
| E10 | V has no function overloading. | — |
| E11 | `string.int()` is silently lossy: `'abc'`→0, `'12abc'`→12, overflow clamps to `2147483647`. | throwaway |
| E13 | Middleware chain, `-prod`, 3 layers: tower 7–16 ns, onion 11–12, manual param 14, typed extractor 19–23. | throwaway |
| E14 | The `json` module is removed in 0.5.3; use `json2.decode[T]` / `json2.encode`. | — |
| E15 | Custom field types in a comptime extractor emit a garbage int literal or invalid C. | throwaway |
| E17 | A custom error is a struct with `msg()`/`code()`; `err is MyError` smartcasts. | throwaway |
| E20 | `net.http.Request.url` is the raw, percent-encoded request target. | — |
| E21 | Method reflection works; the `...args` spread converts strings to declared types silently. | throwaway |
| E22 | `net.http` has no streaming, takeover or sendfile; `Response.body` is a `string`. It does have TLS and HTTP/2. | — |
| E25 | `$for param in F.params` works for a generic fn-type parameter; `$for param in h.params` emits nothing. | throwaway |
| E26 | The `...args` spread corrupts optionals: `?int` receives `Option(1)` for `'3'`, `Option(0)` for `''`. | throwaway |
| E29 | Strict extraction, 3 params: manual 15 ns, args struct 50 ns, inline params 65 ns. | throwaway |
| E33 | Access cost: `voidptr` field 0 ns, state map lookup 8.7 ns, `clear()`+set 25.5 ns, map realloc 77.2 ns. | throwaway |
| E34 | `x()!` inside a non-Result function is a compile error. | throwaway |
| E35 | Conn-in/conn-out 18.7 ns/op; a 32-byte response 0 ns. | throwaway |
| E36 | Attribute schemas work on struct fields and `A.methods`; standalone fn attributes are unreachable. | throwaway |
| E37 | Attributes are single-instance (a duplicate is a compile error); fields may be `string`, integer, `bool` or an enum. | throwaway |
| E39 | A handler value carries no name and no attributes (`typeof(h).name` is the fn type). | throwaway |
| E44 | A `map` field costs 32.8 ns per response, a `[]string` field 0 ns; `&Response` buys nothing (34.6 vs 33.1 ns). | throwaway |
| E56 | Closures must list their captures (`fn [users] ...`); without the list the compiler errors. | throwaway |
| E58 | *(corrected by E86)* A custom error must embed `Error` to be usable in `!T`; a field named `msg` collides with `msg()`. | throwaway |
| E59 | An Option cannot be propagated with `!`; `?`-propagation from a `!` handler is deprecated. | throwaway |
| E61 | A struct cannot be named `Error` anywhere (`cannot register struct 'Error'`). | throwaway |
| E63 | Named arguments require `@[params]` on the argument struct. | throwaway |
| E64 | A pre-composed 3-layer chain costs 12.9 ns/op; composed per request 780 ns (60x). | throwaway |
| E66 | 20 000 own functions compile in 0.73 s cold / 0.07 s cached; `-skip-unused` is obsolete. | throwaway |
| E70 | Typed state keys are not compile-checked: `set(Key[User]{}, &Post{})` compiles. | throwaway |
| E71 | `fn [a] [A] () {}` anchors a heap object against the GC inside a generic fn. | throwaway |
| E73 | `gc_heap_usage()`, `gc_collect`, `gc_enable/disable`, `gc_check_leaks` exist. | throwaway |
| E74 | `[]u8.bytestr()` copies; `buf.str()` returns `[104, 101, ...]`, not the text. | throwaway |
| E75 | An `expired` flag catches a retained `&Ctx` but not a retained `[]u8`, which changes silently. | throwaway |
| E76 | `&T{}` always heap-allocates; `@[heap]` is required only for an escaping bound method value. | throwaway |
| E77 | `bytestr()` costs 15.3 ns for 25 B, 14.8 for 120 B, 85.1 for 1 KB. | throwaway |
| E78 | `src/` root `module vix` + `v.mod` (`base_url: 'src'`) resolves as `import vix`; `v test .` is recursive; `v build .` on a library root fails. | — |
| E79 | `-prod` strips `assert` outside `_test.v` but keeps asserts in tests; `v vet -W` and `v check-md` exit non-zero on findings. | — |
| E80 | `sizeof([]u8)` is 48 B, `sizeof(string)` 24 B; a 7-slice `Ctx` is 400 B, with one `&RawRequest` 216 B. | throwaway |
| E81 | Accessors on a 42-byte query: `query()` hit 72–79 ns, miss 50, `query_string()` 9, `header()` 8.5, cached `path()` 1.2; materializing `[]ParamKV` 169–173 ns. | throwaway |
| E85 | Under `-prealloc` `$if gcboehm` is still true while `gc_heap_usage().total_bytes` is 0; vix does not support `-prealloc` (D234). | throwaway |
| E86 | `IError` is `msg()` + `code() int`; a struct with both needs no embed and smartcasts in `or`. A field `code` coexists with `code() int`. | throwaway |
| E88 | Interpolating an `IError` calls its own `str()` and appends `; code: N` when `code() > 0`. | throwaway |
| E93 | Matching a fixed 4-segment path: hit 55–59 ns, miss 16–18, flat from 10 to 10 000 routes; the `bytes()` variant 61–68. | throwaway |
| E94 | A `mut` capture of a pointer variable captures the stack slot, so a closure outliving its frame reads dead memory; capture the pointer by value. | throwaway |
| E99 | `?bool` is 2 bytes; `Options{reuse_ctx: false}` is `some(false)`, `Options{}` is `none`. | throwaway |
| E100 | A module-level adapter registry needs `__global` and `-enable-globals`; an interface field cannot be `nil`; returning `&App` from a `mut` method needs `@[heap]`. | throwaway |
| E102 | A helper reachable only from a generic is reported `notice: unused function` in a build that never instantiates it; `@[markused]` silences it. | throwaway |
| E103 | The tree builds from `/tmp/notvix` and a git worktree once `v.mod` has `base_url: 'src'` and `vix/alias.v` aliases `vix` to `@VMODROOT/src`; without the alias the first submodule import fails. | — |
| E104 | The dispatcher limits cost 177–180 ns/req against 151 (+18–19%): two monotonic reads ~21 ns, two atomics ~8 ns. | throwaway |
| E105 | Defaults elsewhere: veb 64 MiB body / 64 KiB head / 50 headers / 30 s; V `net.http` 8 MiB / 64 KiB / 50 / 30 s / 1024 slots. | vlib |
| E106 | `for b in raw` over `[]u8` is 10x slower than an index loop: 1043 vs 96 ns for 590 B. | throwaway |
| E107 | `recover()` returns only the message; a recover frame costs 28 ns and the request +6% (192 vs 181–182 ns). | throwaway |
| E108 | `stdatomic.add_u64` returns the new value; `fetch_add_u64` returns the previous one. | throwaway |
| E112 | The serializer costs 43 ns/op; interpolated strings 87–88 ns; stdlib `write_to` 220 ns. No allocation on Linux, one `ensure_cap` on BSD. | throwaway |
| E124 | Four single-byte searches vs one byte loop: 1-byte value 11 vs 6 ns, 56-byte cookie 16 vs 37, 292-byte CSP 26 vs 148. | throwaway |
| E137 | A JSON log line 416 B / 299 ns, text 240 B / 86 ns; end to end +105 ns (+208 B) for text and +255 ns (+416 B) for JSON. | throwaway |
| E138 | A recover frame costs 6 ns and 0 B: 151–155 ns without it, 158–159 with it. | `v -prod run benchmarks/dispatch.v` |
| E139 | Splitting `vix.middleware` into packages saves a logger-only program 20 496 B (542 432 vs 562 928). | throwaway |
| E144 | A UUIDv7 costs 55 ns / 48 B; `request_id` adds ~95 ns / 144 B (156 → 250 ns). `time.utc().unix_milli()` 40 ns vs `time.now()` 271 ns. | `VIX_BENCH=1 v -prod -stats test src/middleware/request_id/request_id_bench_test.v` |
| E145 | The global chain costs no measurable time: 200 ns/op against 192 before; three middleware layers stay at 9 ns. | `v -prod run benchmarks/dispatch.v` |
| E146 | A CORS grant costs 56 ns and no allocation; an echoed origin 109 ns / 32 B; a granted preflight 482.8 vs 177.0 ns for the automatic `OPTIONS`. | `VIX_BENCH=1 v -prod -stats test src/middleware/cors/cors_bench_test.v` |
| E148 | A streamed body costs one copy: 64 KiB in 1629–2333 ns (one piece) or 2692–3428 (4 KiB pieces), against 1772–2427 buffered; chunked with no length 5991–7385; `io.read_all` 8337–9896; chunk-wise consumption 1593–1889. | `VIX_BENCH=1 v -prod test src/query_bench_test.v` |
| E149 | The in-place `Accept-Encoding` scan costs 39 ns and 0 B for the browser value against 475 ns and 544 B split; a coded answer from the index drops 1115 → 871 ns. | `VIX_BENCH=1 v -prod -stats test src/plugin/assets/assets_bench_test.v` |
| E152 | A streamed multipart body is parsed without holding it: 11.7–12.6 µs / 206 KB for a 64 KiB upload in 4 KiB pieces; buffered 3.66–3.83 µs / 1008 B; a spilled file part 379–382 µs / 75.5 KB. | `VIX_BENCH=1 v -prod -stats test src/multipart_bench_test.v` |
| E153 | `Request.json` decodes a 96-byte object in 519–534 ns / 528 B against 622–638 / 624 for `json2.decode(c.req.body_str()!)`; streamed in 8 B pieces 716–735 / 800. | `VIX_BENCH=1 v -prod -stats test src/json_bench_test.v` |
| E154 | An SSE event encoded into a reused buffer costs 60.6–60.9 ns / 0 B (one line) and 82.3–82.7 (four); a comment 11.0; `encode()` 95.8–97.7 / 320 B; vlib's encoder 155.1–158.1 / 608 B. Importing `net.http` adds 67 584 B. | `VIX_BENCH=1 v -prod -stats test src/sse_bench_test.v` |
| E155 | A route that reads nothing reports 0 B/op (was 48) and the dispatcher drops 197–198 → 178–185 ns/op; the param row 96 → 32 B/op. | `v -prod run benchmarks/dispatch.v` |
| E156 | A borrowed header lookup on a 20-header block: first 35.9–38.6 ns / 16 B, 16th 390–400 / 16, absent 440–453 / 0; a per-request split 753–760 / 640 and 3936 B to build the list. | `VIX_BENCH=1 v -prod -stats test src/query_bench_test.v` |
| E157 | A request that reads headers, carries two params and sets one state value allocates 544 B/op through a fresh `Ctx` and 144 B/op seeded; the three arrays are 400 B. | `v -prod run benchmarks/dispatch.v` |
| E158 | Handing the three arrays over is worth 45 ns/op: 508–511 without the seed, 463–464 with it. | `v -prod run benchmarks/dispatch.v` |
| E160 | The takeover branch is inside the loopback noise: hello 79.3–80.2 vs 78.9–85.3 µs/op, json 80.0–83.7 vs 79.7–81.6, five middleware 81.2–85.1 vs 80.5–81.0, one param 79.8–80.2 vs 80.5–80.8. | `v -prod run benchmarks/e2e.v` |
| E161 | A detached connection costs one OS thread and ~36 KB RSS: 200 connections take the thread count 1 → 201 and RSS 3136 → 10 480 KB; `stop` closes them in 4–15 ms. | `v -prod run benchmarks/rt_soak.v` |
| E162 | An idle hub connection costs 8617 B at a 4096-byte buffer, 4515 at 2048/3072, 1032 at 512; the bookkeeping is ~1 KB. | `v -prod -o bin/hub_bench src/hub/hub_bench_test.v` |
| E163 | 10 000 subscribers and 10 000 peers: 20 000 events/s all delivered, publish p50 45 µs / p99 235 µs, loops at 42.9% and 23.5% of one core, RSS plateau after ~2.5 min, 5034 B per connection over both ends. | `v -prod run benchmarks/hub_soak.v -- --seconds 300` |
| E166 | Importing `net.websocket` for one frame decoder costs 43.15 s of `-prod` build and 308 240 B against 0.72 s and 33 424 B; `net.http` alone is 33.35 s and 270 928 B. | `v -prod -o /tmp/x build <file>.v` |
| E167 | A hub timer armed from a request thread did not fire while the loop waited (2.3 s late); after D144 the close arrives within 250 ms. | `v test src/plugin/ws` |
| E168 | A broadcast to 1000 SSE subscribers costs 6.2 µs p50 / 20.5 p99 to enqueue and 18.4 ms p50 / 23.3 p99 to the last byte, 18.4 µs per subscriber per event. | `v -prod run benchmarks/sse.v` |
| E169 | The parsed-form pointer costs 8 B in the context but no allocator bytes: `Request` 264 B, `Ctx` 392 B, `GC_size(&Ctx{})` 512 B for both layouts; dispatch 504 vs 503–505 ns. | `v -prod run benchmarks/ctx.v` |
| E170 | A cached `Request.form()` costs 8.6–8.8 ns / 0 B; parsing a 70 B urlencoded body and reading one field 719–724 ns / 2144 B. | `VIX_BENCH=1 src/form_bench_test.v` |
| E171 | A 50 ms job on the loop takes the turn p50 52 459 µs / p99 852 050 (6 ticks); idle 1148/1809; pooled (8 workers) 1152/2876. | `v -prod run benchmarks/pool_loop.v` |
| E172 | One field through `form_value` costs 267.1 ns / 1264 B against 528.8 / 2144 for `form()` and reading one field; a cached `form_value` costs 3.1 ns / 0 B against 4.0 / 0 for a cached `form()`. | `VIX_BENCH=1 v -prod -stats test src/form_bench_test.v` |
| E173 | Static guards under the route mount: `static_compressible` 3–16 ns, `static_quality` 53–58 ns (browser value) / 15–16 (`gzip`), against `gzip.compress` 8.8–9.2 µs and a whole mount request 5.28–5.4 µs. | `VIX_BENCH=1 v -prod -stats test src/plugin/assets/assets_bench_test.v` |
| E174 | The startup index serves a 760 B file in 767–771 ns against 5281–5285 for a per-request lookup and 144–149 for no mount; indexing costs 2284–2326 ns and 667–684 B per file. | `VIX_BENCH=1 v -prod -stats test src/plugin/assets/assets_bench_test.v` |
| E176 | The peer address costs 24 B of `RawRequest` — 336 → 360 B — and nothing in the hot path: `Ctx` 392 B, `Request` 264 B, `Response` 128 B unchanged. The adapter pays one `getpeername` per request and only when `Options.trusted_proxy` is set. | `v -prod run benchmarks/ctx.v` |
| E177 | The peer lookup through `net.peer_addr_from_socket_handle` costs 361 ns and the rendered literal 474 ns, against 340 ns for a whole request; a per-request lookup therefore stays opt-in. | `v -prod run benchmarks/peer_addr.v` |
| E182 | A 4 MiB `File` body with `sendfile` reaches 7568 MiB/s on Linux aarch64 against 3550 MiB/s for chunked read/write (2.1x); on macOS arm64 loopback 712 vs 647 MiB/s, Unix socket pair 1783–1863 vs 834–1008. | `env VIX_BENCH=1 v -prod -stats test src/socket_server/file_bench_test.v` |
| E184 | `App.serve_into` costs 76 ns/op with the deadline off against 96 ns/op with two clock reads and a panic middleware layer (21% less: ~17 ns clocks, 3 ns layer). | `v -prod run benchmarks/dispatch.v` and `v -prod run benchmarks/ctx.v` |
| E186 | The 4 KiB read buffer costs 7 815 B/conn for 2000 keep-alive connections with one 2-byte answer against 69 345 B/conn at 64 KiB (8.9x); throughput unchanged (26 633 vs 26 543 req/s). | `src/socket_server/conn_test.v`; RSS probe, macOS arm64 |
| E187 | A taken connection is a view, not a copy: 2000 keep-alive connections cost 7 569–7 586 B/conn against 7 840 with a per-connection `net.TcpConn` copy (285 B, 3.7%). | RSS probe of E186, macOS arm64 |
| E193 | `vix.jsondoc` owns every string and number, so `Doc.encode` reads no request bytes: parses the 4096-body corpus at 510 MB/s and parse/reorder/encode at 288 MB/s. | `v -prod run benchmarks/jsondoc.v corpus/json` |
| E194 | The transport `Date` line is within noise: `write_response` 29 ns/op vs `write_response_dated` 29 ns/op (200, one header, 12 B body, 1M iterations); the per-worker cache formats once per second and allocates nothing per response. | `env VIX_BENCH=1 v -prod -stats test src/adapter/kit/write_bench_test.v` |
| E196 | `Response.json` into the reused buffer: 117 ns/16.1 B for the small DTO against 151 ns/303.9 B via `json2.encode`; 6.93–7.04 µs/23.6 B for the 50-item page against 8.10 µs/24 512.6 B. | `v -prod run benchmarks/response_body.v` |
| E197 | `Response.html_bytes` renders the 96 KB page in 13.4–14.2 µs/516 B against 18.2–21.3 µs/385 408 B for builder→string→`Response.html`; a prebuilt string is 1.1–1.6 µs/16 B. | `v -prod run benchmarks/response_body.v` |
| E198 | The response serializer copies the raw header block as bytes instead of allocating a string: `write_response` 15 ns/op against 27 ns/op for one header and a 12 B body, and 0 B/op against 16 B/op over 1000 calls. | `env VIX_BENCH=1 v -prod -stats test src/adapter/kit/write_bench_test.v` |
| E199 | An absent request id allocates nothing: logger text 464 B/op against 480 B/op and logger JSON 672 B/op against 688 B/op; 0 B against 16 368 B over 1000 calls. | `env VIX_BENCH=1 v -prod -stats test src/middleware/logger/logger_bench_test.v` |
| E200 | gzip compresses a `Text` body without copying it: 24 352 ns/op and 72 351 B/op against 25 718 ns/op and 76 479 B/op for a 4 KiB body, saving 4 128 B/op. | `env VIX_BENCH=1 v -prod -stats test src/middleware/gzip/gzip_bench_test.v` |
| E206 | An interface parameter boxes the value on every call and `string.str()` clones the body: an interface-typed `Response.text` made the gzip text-body test allocate 3 888 656 B against 3 858 176 B for the bytes body over 100 requests; the generic `text[T](s T)` with the `string` fast path passes the same check with no extra allocation. | `v test src/middleware/gzip/gzip_test.v -run-only test_gzip_does_not_copy_a_text_body` |
| E207 | Temporary header views remove the echo copies: CORS echoed origin 178.0 → 170–174 ns/op and 64 → 32 B/op; granted preflight 446.3 → 441–446 ns/op and 48 → 32 B/op; an inbound request id 302.6 → 298–304 ns/op and 672 → 608 B/op. | `env VIX_BENCH=1 v -prod -stats test src/middleware/cors/cors_bench_test.v` |
| E208 | gzip scans response headers in place: a 4 KiB text response with explicit `Content-Type` and `Vary` costs 471 → 368–377 ns/op and 775 → 551–554 B/op (~2.12 → 2.65–2.72 M req/s), while the no-explicit-header compressed path stays within noise at 72 416/72 417 B/op. | `env VIX_BENCH=1 v -prod -stats test src/middleware/gzip/gzip_bench_test.v` |
| E210 | Strict integer accessors parse raw query/path bytes in one pass and allocate nothing: `query_i32` hit 33.8 ns/op and 0.0 B/op, `query_i64` 33.4/0.0, `param_i32` 5.9/0.0; a miss still allocates the 400 error message (176.1 B/op). | `env VIX_BENCH=1 v -prod -stats test src/query_bench_test.v` |
| E211 | Unsigned and float accessors keep the same zero-allocation path: `query_u32` 33.6 ns/op, `query_u64` 33.4, `query_f32` 98.5, `query_f64` 97.9, all 0.0 B/op. | `env VIX_BENCH=1 v -prod -stats test src/query_bench_test.v` |
| E215 | Middleware benchmark after factories: 0 ns no middleware, 9 ns/op three precomposed layers, 781 ns/op and 86.8x when the chain is rebuilt per request. | `v -prod run benchmarks/middleware.v` |
| E220 | Reusable `jsondoc.Doc` buffers: on a 313-byte sample repeated 4096 times, parse 400.8 MB/s / 2 399.1 B/op fresh vs 613.0 MB/s / 0.0 B/op reused; parse+encode 261.5 MB/s / 3 520.0 B/op fresh vs 387.8 MB/s / 0.0 B/op reused. | `v -prod run benchmarks/jsondoc.v`; `v test src/jsondoc/` |
| E221 | Router `Trie.match`: hit 33–36 ns/op and miss 9 ns/op across 10–10 000 routes. HTTP/1 `parse_request`: minimal 32 ns/op, 10-header 155 ns/op, 22-header 207 ns/op. Response head `kit.write_head`: 15 ns/op plain, 16 ns/op dated. Dispatch floor `GET /ping` 44 ns/op and 0 B/op; `GET /baseline11` and `POST /baseline11` (body_i64) 0 B/op; `GET /users/{id}` param 32 B/op. | `v -prod run benchmarks/dispatch.v`; `env VIX_BENCH=1 v -prod -stats test src/router_bench_test.v`; `env VIX_BENCH=1 v -prod -stats test src/http1/parse_bench_test.v` |
| E223 | In a 4-CPU container, `nproc` reports 4 while `taskset -c 0-1 nproc` reports 2; under `taskset -c 0-1`, `vix.internal.cpu.available_cpus()` returns 2 while `runtime.nr_cpus()` still returns 4. | `podman ... taskset -c 0-1 /opt/v/v -gc none ...` |
| E225 | `time.now().unix_milli()` costs 270 ns/op on 1 thread and 775 ns/op on 4 threads; `time.utc().unix_milli()` 36 and 23 ns/op; `time.ticks()` 14 and 4 ns/op. | `v -prod run benchmarks/clock.v` |
| E226 | Per-lane `ScratchStore`: `serve_into` 73 ns/op with no key, 76 ns/op with a key registered but untouched (3 ns/op), 81 ns/op with the key touched and reset (8 ns/op), against 20–22 ns for the old pooled keyed path. | `v -prod run benchmarks/scratch.v` |
| E227 | After removing `InflightCounter` and its two per-request shard RMWs, `serve_into` reports 69 ns/op and `GET /ping` 36 ns/op. | `v -prod run benchmarks/dispatch.v` |
| E236 | Burst pool on one worker with 100 concurrent connections and 32 KiB `Bytes` responses: default GC baseline 2 976 KB, peak/idle 3 552 KB (+576 KB); `-gc none` 2 336 KB, peak/idle 2 816 KB (+480 KB); the lane keeps only its read pool, output pool and one 32 KiB scratch within the 512 KiB per-pool cap. | `v -prod run benchmarks/burst_pools.v -- --burst --connections 100` |
| E241 | Stricter HTTP/1.1 head validation is inside the 20% gate and faster than the previous implementation: `parse_request` 35 ns/op for the 37 B minimal request, 162 ns/op for the 457 B 10-header head, 214 ns/op for the 557 B 22-header head; the parent revision is 34/159/209. | `env VIX_BENCH=1 v -prod -stats test src/http1/parse_bench_test.v` |
| E243 | Gzip levels 2, 4 and 6 on the HttpArena `json-comp` workload: level 2 is 1608 B/response and 104 592 / 95 568 rps (82.1 / 82.3% of level 4); level 4 is 1457 B and 104 627 / 95 275 rps (100%); level 6 is 1426 B and 97 645 / 88 653 rps (97.4 / 97.0%). Level 4 wins at both connection counts. | `tmp/run_gzip_levels.sh` (local 4-vCPU arm64 podman) |
| E244 | The independent V RFC 1951/1952 encoder: a 4 KiB text body is 8 069 ns/op and 864 B/op (second pass), with a 332 B compressed body; levels 1/4/6/9 are 7 721/7 840/7 710/7 720 ns/op with the same body, and repeated calls allocate no encoder heap after warmup. | `env VIX_BENCH=1 v -prod -stats test src/middleware/gzip/gzip_bench_test.v` |
| E250 | WebSocket frame fast paths: unmasking a 64 B payload costs 1 ns/op word-at-a-time against 31 ns/op bytewise, and ASCII-first validation of a 1024 B ASCII payload costs 69 ns/op against 2 433 ns/op for `utf8.validate`; every frame is allocation-free. | `env VIX_BENCH=1 v -prod -stats test src/plugin/ws/frame_bench_test.v` |
| E254 | Monotonic-ns hub timers and `epoll_pwait2` on a 4-vCPU arm64 podman with `GET /delay/10`: 4000 connections 307.38k → 372.12k rps (+21%), avg 13.03 → 10.75 ms, p99 17.00 → 12.00 ms; mid-turn slicing was slower (220–250k rps). | local podman gcannon run |
| E255 | Loop-owned hub output fast path: private loop-append benchmark 29.1 ns/frame for one frame per turn and 21.1 ns/frame for sixteen frames per turn; the `echo-ws-pipeline` A/B improves on the loop-owned write path. | `src/plugin/ws` benchmark, macOS arm64 |
| E256 | WebSocket churn fast path: handshake key validation, SHA-1 digest and `Sec-WebSocket-Accept` stay on the stack, `WsHandler.capture_request` defaults to false, `Ws.pending` starts empty, `Ws` objects are reused from a bounded per-route/per-loop free list, and the accepted peer is an inline `[46]u8` view. | `v test src/plugin/ws/ws_test.v src/hub/conn_test.v src/http1/trusted_test.v` |
| E257 | After the transport split into `socket_server` and `http1`: http1 hello 89 354 ns/op / 11 191 req/s, json 90 255 ns/op, 5 middleware 89 622 ns/op, 1 param 89 763 ns/op; parser 36/162/214 ns/op for minimal/browser/22 headers, within the 20% gate. | `v -prod run benchmarks/e2e.v`; `env VIX_BENCH=1 v -prod -stats test src/http1/parse_bench_test.v` |
| E258 | Unix listeners and configurable TLS ALPN: `src/socket_server/address_test.v` covers bind, bound path, stale path rejection, `unlink_existing`, non-socket refusal, missing parent and unlink on shutdown; `src/http1/unix_test.v` covers keep-alive over a Unix socket and empty peer address; `src/http1/tls_test.v` verifies ALPN selection. | `v test src/socket_server/ src/http1/ src/http2/` |
| E259 | HTTP/2 codec: frame header decode 3 ns/op, HPACK decode of a 7-field request 644 ns/op, HPACK encode of a 4-field response 147 ns/op (4 B) after warmup. | `env VIX_BENCH=1 v -prod -stats test src/http2/codec_bench_test.v` |
| E260 | `vix.http2` serves h2 over TLS ALPN `h2`, h2c prior knowledge and falls back to HTTP/1.1 on the same mixed listener; h2c GET, multiplexed streams, streaming bodies, plaintext fallback and TLS ALPN `h2` pass. | `v test src/http2/`; `v test src/socket_server/ src/http1/ src/http2/` |
| E261 | HTTP/2 multiplexing, streaming, h2c Upgrade and stream takeover: `src/http2/task.v` adds the `TaskExecutor` seam and a mutex-protected `ScratchPool`; `HTTP2-Settings` validation, `101 Switching Protocols`, pipelined bytes, SETTINGS first frame and stream 1 mapping pass. | `v test src/http2/` |
| E262 | HTTP/2 hardening and acceptance: malformed input, shutdown races, stream reset, max concurrent streams, PING ACK, slow-handler shutdown, DATA-blocked stream abort and idle timeout are covered; `curl 8.7.1` with nghttp2 passes h2c prior-knowledge GET/POST, h2c Upgrade GET/POST and TLS ALPN `h2`. | `v test src/http2/` |
| E263 | HTTP/2 conformance and receive backpressure: `h2spec 2.6.0 -S` passes on plaintext h2c and TLS ALPN `h2` (147 tests, 146 passed, 1 skipped, 0 failed each); DATA is queued only within `max_body_size` and credit returns when the handler consumes the body or the stream closes. | `h2spec 2.6.0 -S` |
| E264 | M:N readiness: the task seam moved to the core as `vix.TaskExecutor`/`vix.ThreadExecutor`; `http2.Options.executor` and `rt.serve` use it; `abort_task` resets incomplete streams with `RST_STREAM(CANCEL)`; WebSocket attach uses thread-safe `Hub.post`. | `v test src/http2/ src/rt/ src/plugin/ws/` |
| E265 | Closure-free task submission: `vix.Task` is a `run()` interface implemented directly by `H2Stream` and `DetachedTask`, so request tasks and detached connections create no closure retained by the V 0.5.3 closure runtime. | `v test src/http2/ src/rt/ src/plugin/ws/`; `v -gc none test src/rt/rt_test.v src/http2/server_test.v` |
| E266 | Public server API redesign: `TlsConfig` grouping, embedded transport options in `http2.Options`, concrete `&Server` returns and `alpn`-without-cert rejection pass; protocol performance is unchanged. | `v test src/socket_server/ src/http1/ src/http2/`; `v -prod run benchmarks/h2_e2e.v` |
| E268 | Linux kTLS TLS 1.3 transport fixes: `TlsConn` captures the negotiated ALPN before kTLS frees the mbedTLS context, and kTLS RX leaves `TLS_RX_EXPECT_NO_PAD` unset because opportunistic zero-copy receive can corrupt plaintext across records on Linux 6.15. | `v test src/http2/server_test.v`; `v test src/http1/tls_linux_test.v` |
| E275 | Validation success path: `validate.validate` 4-field DTO 332.5 ns/op, 160.0 B/op; `json2.decode` 493.3 ns/op, 384.0 B/op; required-scan 140.5 ns/op, 144.0 B/op; full HTTP 996.8 ns/op, 1455.9 B/op. | `env VIX_BENCH=1 v -prod -stats test src/plugin/validate/validate_bench_test.v` |
| E276 | `@[direct_array_access]` on verified hot loops: `header(.host)` 87 → 73 ns/op, `headers() 3` 145 → 130 ns/op, seeded read 212 → 199 ns/op; borrowed header hit 83 → 66 ns/op, miss 70 → 54 ns/op, 20-header 16th 393 → 302 ns/op. | `v -prod run benchmarks/dispatch.v`; `env VIX_BENCH=1 v -prod -stats test src/query_bench_test.v` |
| E278 | Concurrent shutdown releases workers once: the final release re-checks `quiesced` under the server lock, preventing a double free when two callers wait for the same quiescence. | `v test src/http1/serve_test.v -run-only test_concurrent_shutdowns_wait_for_the_same_quiescence` |
| E279 | Ranged `File` body layout: `sizeof(Ctx) = 456 B`, `sizeof(Request) = 264 B`, `sizeof(Response) = 192 B`, `sizeof(Reply) = 80 B`; `File` 40 B, `Body` 48 B. | `v -prod run benchmarks/ctx.v`; `v test src/response_test.v src/ctx_test.v src/conn_test.v` |
| E281 | Ranged `File` edge semantics: malformed `Range` is ignored on empty files and non-GET/HEAD methods, handler `206` with an empty slice is a `500`, `206`/`416` carry `Accept-Ranges`, full-file ranges still use sendfile, and `kit.Head` serializes `Content-Range` without an extra allocation. | `v make.vsh check` |
| E282 | Ranged `File` edge fixes: an overflowing `Range` bound saturates, so an overflowing start is `416` while overflowing end/suffix clamps to the whole file; `FilePlan.unsatisfiable` separates a generated `416` from a handler-chosen `416` File body; file streaming seeks once and reads sequentially. | `v test src/http1/serve_test.v src/http2/server_test.v src/adapter/kit/write_test.v` |
| E284 | Removal of the legacy `fasthttp` adapter: `src/adapter/fast/` is gone, `benchmarks/e2e.v` measures only `http1`, `benchmarks/soak.v` runs on `http1`; http1 hello 98 579 ns/op / 10 144 req/s; 5 s soak passes all four gates (5 000 req/s, p99 163 µs, heap flat at 2.11 MB, RSS 5.6 MB). | `v make.vsh check`; `v -prod run benchmarks/e2e.v`; `v -prod run benchmarks/soak.v -- --seconds 5` |
| E285 | Background services: `src/service_test.v` covers order, names, empty/duplicate name validation, failed and panicking starts and stops, concurrent stop during start, aggregated stop errors, a hung stop timeout and stop before run. | `v make.vsh check`; `v -o bin/hello build examples/hello` |
| E286 | Current hot-path layout on macOS arm64: `sizeof(Ctx) = 456 B`, `sizeof(Request) = 264 B`, `sizeof(Response) = 192 B`, `sizeof(Reply) = 80 B`; `&Ctx{}` 83 ns/op, `reset()` 5 ns/op, `param()` hit 8 ns/op (15 with `%20`), miss 6 ns/op, `set()+get` 3 ns/op, `app[T]()` 0 ns/op, header append 20/15 ns/op. | `v -prod run benchmarks/ctx.v` |
| E287 | Hot-path layout after the response/header cleanup: `sizeof(Ctx) = 456 B`, `sizeof(Request) = 264 B`, `sizeof(Response) = 192 B`, `sizeof(Reply) = 80 B`; `&Ctx{}` 93 ns/op, `reset()` 5 ns/op, `param()` hit 8 ns/op (15 with `%20`), miss 6 ns/op, `set()+get` 3 ns/op, `app[T]()` 0 ns/op, header append 21/15 ns/op. | `v -prod run benchmarks/ctx.v` |

---

## 2. Decisions

Historical ids referenced by older notes: `D33/D35 → D270/D273`, `D54 → D227`,
`D238/D241 → D246`, `D272 → D273`.

| ID | Decision |
| --- | --- |
| D0 | Language is V. |
| D1 | Composable dependency-free core plus opt-in modules. |
| D2 | Interchangeable transports behind the `vix.Server` seam (`http1`, `http2`); no adapter registry (D72). |
| D3 | Routes are registered centrally in one or two route files, via controller methods or standalone functions. |
| D4 | A handler receives `mut Ctx`, reads `c.req`, writes `c.resp`, and returns `!`; it fills the response instead of returning a value, so producing an error is explicit. |
| D5 | The core is dependency-free; optional features live in submodules and are imported only when used. |
| D6 | Audience: own projects and the V community, no deadline. |
| D7 | Middleware is tower/Rack style: `Layer` is `fn (Handler) Handler`, order is call order, and `before` is sugar over a layer. |
| D8 | Dependencies live in `App` plus one dedicated `voidptr`; request-scoped values live in `ctx.state`; params, headers and state are slices of `KV`, never maps. |
| D10 | Router: `{id}` and `{*path}`, matching the raw percent-encoded path, static > param > wildcard regardless of registration order, 405 with `Allow`, strict trailing slash, case-sensitive, host filter reserved. |
| D11 | No hard dependency on `veb`. |
| D14 | Errors are `HttpError{status, code, kind, message}`, negotiated with `Accept` (problem+json, HTML, text); dev shows the message, prod the code; custom `error_handler`/`on_status` hooks; anything else is a 500. |
| D16 | The in-process client is the primary test layer; socket tests cover transports and wire behaviour. |
| D17 | `Ctx` is per-request and never shared; `App` is thread-safe or read-only after startup; no globals, no hidden pool. |
| D25 | No extractor DSL; manual parsing and the typed accessors are the documented API. |
| D26 | Middleware runs at four levels — global, pipeline, group, route — in that order, unwinding in reverse. |
| D27 | Controllers are plain `@[heap]` structs with `&self` methods, registered explicitly; no base class and no route attributes. |
| D29 | `Ctx[A]` generics are rejected; application dependencies are reachable through `App` and one dedicated field. |
| D30 | Global state lives in the user's `App` struct; request-scoped values go in `ctx.state`. |
| D31 | Conn-in/conn-out is rejected: handlers fill `Ctx` and report failure with `!`. |
| D32 | Custom attributes are used for exactly one thing: DTO validation. |
| D36 | Named routes ship with enum-typed names; `r.get` is generic over the target (path or enum). |
| D39 | Naming is opt-in; every route has a free id equal to its pattern, which logs and metrics use. |
| D40 | Route enums are per module and namespaced by type. |
| D41 | Enum paths are relative to the mount point. |
| D42 | Third-party middleware is plain `vix.Middleware` values: no registry, no manifest, no global state. |
| D43 | The middleware chain is composed once at registration and stored with the route entry; never composed per request. |
| D44 | Coupling middleware to `vix.Ctx`/`vix.Response` is accepted; the handler shape is the portable part. |
| D45 | One `vix` module holds the types and the router; only optional or heavy parts are submodules. |
| D47 | Borrowed adapter data stays private; handlers use copying accessors and the documented request-scoped views (D242, D243), never adapter internals. |
| D48 | GC is a first-class test target: a soak with a bounded heap and a bounded p99, won by allocation rate ≈ 0. |
| D49 | `App` keeps the user's app alive with a closure anchor; the docs require `@[heap]` on it. |
| D51 | Copy-on-access is the default; `raw_header()` is the documented escape hatch, and a borrowed view never outlives its request. |
| D53 | `ctx.state` carries a runtime type tag; keys are namespaced by convention. |
| D55 | `around` middleware is the primary form and `before` is sugar; `after` cannot see a handler error and is removed. |
| D56 | Copy-on-access is the default, with `raw_header()` as a documented escape hatch. |
| D57 | `vix.before` stays; `vix.after` is removed; post-processing is a raw middleware. |
| D58 | `Ctx` borrows the request through one private `&RawRequest`. |
| D59 | `RawRequest.query` is the bare query component; `+` decodes to a space in query values only; duplicates return the first value. |
| D60 | Query parameters are read by an allocation-free scan, never materialized; a malformed escape stays literal. |
| D61 | `RawRequest` carries the raw header block and `header()` splits it lazily. |
| D62 | `ctx.try_get[T]` is named `ctx.get_opt[T]`; the stdlib reserves `try_*` for a fallible attempt. |
| D63 | Minimal response shapes: no variant carries a content type; `CookieOpts` defaults to `path: '/'`, `http_only: true`, `same_site: .lax`; a builder returns a modified copy. |
| D65 | Request state belongs to a logical task or request, never to an OS thread; no request code keys on thread identity. |
| D66 | `HttpError` does not embed `Error`; it declares `implements IError` and provides `msg()`/`code()`. `fail` takes `@[params] FailOpts`; rendering takes `@[params] RenderOpts{accept, env}`. |
| D67 | Header names are an enum in the API and strings in storage; `_custom` forms take arbitrary names; builders stay infallible and validation happens at the write. |
| D68 | `url_for` percent-encodes every value and leaves `/` literal only in `{*rest}`; `route_names()` is sorted; `check_names[T]()` fails at startup. |
| D70 | A miss is a 404 and a method mismatch a 405 with `Allow`, both rendered by the error renderer. |
| D71 | `Options.env` is optional (`?Env`); the other fields use the zero as "unset"; code always wins over the environment. |
| D72 | A transport is a value passed to `App.run`; there is no registry and no `register_adapter`. |
| D73 | `App.configure(opts) &App` merges only the fields the caller set. |
| D74 | The in-process client is `vix.test` over the public `App.serve_into`; `App.serve(raw)` is the one-shot wrapper. |
| D76 | Request limits are enforced by the dispatcher and are `HttpError`: body 413, headers 431, deadline 504; `Limits` is `@[params]` and a zero field means the default except `request_timeout` (D185); there is no `max_concurrent` (D223). |
| D78 | Graceful shutdown is `App.stop()`, an atomic flag the dispatcher reads and a bounded wait; the signal handler only raises an atomic flag and writes one byte to a pipe, and a watcher blocked on that pipe calls `stop`. |
| D82 | There is one request-body limit per application; per-route body limits are removed. |
| D83 | The transport owns the HTTP/1.1 serializer: one sizing pass, one `vmemcpy` pass, one real `Content-Length`, transport headers from a handler dropped, `204`/`304` bodyless, `HEAD` without a body. |
| D84 | A `Stream` body carries a producer that writes into `io.Writer`. |
| D85 | The transport writes `File` with sendfile or chunked read/write, `Stream` chunked over a takeover, and strips a `HEAD` body; a producer that fails closes the connection without the terminator. |
| D88 | The dispatcher answers `OPTIONS` for every known path with a bodyless `204` and `Allow`; a registered route always wins. |
| D89 | The transport decodes a chunked request body in place under `max_body_size`. |
| D90 | A `File` response answers one byte range; a multi-range or malformed header is ignored; a short read is a 500; the full range contract is D276–D278. |
| D91 | Every header the framework writes is spelled by `HeaderName`, and `vix.request_header` exposes the raw request header lookup. |
| D93 | `reuse_ctx` is removed: every request gets a `Ctx` value and the transport reuses only `RawRequest` and its backing arrays. |
| D94 | The header-count check is bounded by the limit, not by the block. |
| D95 | The context holds the `App` pointer, so `c.path_for`/`c.url_for` work without a captured pointer. |
| D96 | `url_for` is the absolute form — `Options.base_url` plus `path_for` — and an unset or malformed base URL is an error. |
| D97 | The error renderer is a replaceable strategy and is used by the dispatcher for 404, 405, limits and handler errors. |
| D98 | The finished answer is `Reply`; `Response` is the live response half inside `Ctx`. A handler fills `Ctx` and returns `!`. |
| D99 | `Ctx` is two named halves, `req Request` and `resp Response`; lifecycle accessors stay on `Ctx`. |
| D100 | Request scratch is keyed per middleware (`ScratchKey`), entered per request and resets itself through `Resettable`. |
| D101 | The static mount owns the representation and the conditional request, not the framing: `Range` stays with the transport. |
| D102 | `write_file` honours `If-Range`: a range is answered only against the validator the client holds, strongly compared. |
| D103 | The pure URL primitives live in `vix.url`; the scanners that read borrowed bytes stay private in `vix`. |
| D104 | The media-type table lives in the core as `vix.mime_for`. |
| D106 | The logger is a middleware with a function sink, and its route id is the matched pattern. |
| D107 | Each middleware is its own package under `src/middleware/`, named after the concern, and its factory drops the prefix (`logger.new`, `cors.new`). |
| D108 | `assets.serve_file` writes the validators for a file a handler names and resolves no path. |
| D109 | A static mount can be indexed once at registration (`StaticOpts.scan`); `auto` indexes a `mount` and keeps a `handler` live; the index is the only lookup and is a snapshot. |
| D110 | `StaticOpts.skip_hidden` refuses a dot segment in both lookup modes and filters nothing else; off by default. |
| D111 | `StaticOpts.encoders []Encoder` replaces `gzip bool`; the mount imports no codec; compression stays off by default. |
| D112 | A mount can answer from a pre-compressed sidecar (`StaticOpts.precompressed`), chosen before an encoder, never for a `Range`. |
| D113 | Panic recovery stays in the dispatcher; there is no `recover` middleware package. |
| D114 | `src/middleware/request_id/` gives every request an id from `vix.uuidv7` and commits the response header so an error render keeps it. |
| D115 | Global middleware wraps the dispatcher (`App.use`), composed once, and the core recover frame is the head of that chain. |
| D117 | A malformed method enters the chain as `Method.unknown`; `register` rejects it. |
| D118 | A 405 carries `Allow` on the error, and the renderer writes it after trimming the block. |
| D119 | Global middleware is registered with `App.use`; `Router` has no `use`. |
| D120 | Registration is refused once `run` takes the transport. |
| D121 | `on_status` is a list and `on_panic` is a separate hook, both on the `App`. |
| D122 | `src/middleware/cors/` grants cross-origin access and answers a granted preflight itself, before the match. |
| D123 | `src/middleware/timeout/` narrows the request deadline for its scope; the dispatcher still renders the 504. |
| D124 | The request body is read once through a `BodySource` (`Buffered \| Streaming`); a handler reads it as a string, bytes, form, JSON or reader; `raw_body()` is removed. |
| D125 | A stream producer writes into `io.Writer`; `StreamWriter` is gone. |
| D126 | A streamed body is read into the buffer the returned string points at, growing only after a one-byte probe. |
| D127 | A `multipart/form-data` body is parsed once, in wire order, all or nothing; a buffered part is a view; `Part.save` accepts one path component. |
| D128 | `Request.json[T]` decodes from a view when the body is buffered, from the reader when it streams, and answers `400 invalid_json` for a non-JSON body. |
| D129 | `Multipart.field(name) ?string` and `Multipart.file(name) ?Part` are the named lookups. |
| D130 | A streamed body reports whether it was drained (`body_drained`) and the transport decides whether to discard or close. |
| D131 | A streamed file part spills to an exclusive temp file past `MultipartOpts.memory_threshold`; a buffered part stays a view; a field never spills. |
| D132 | SSE events are encoded by the core (`SSEEvent`, `SSESender`), and the encoder is injection-safe by construction. |
| D133 | A handler can take its connection away from the transport: `Conn` in the core, `Takeover{none, takeover, detach}` in the `Response` padding, full hijack. |
| D134 | The transport hands the connection over and never touches it again; the mark is read before the body switch. |
| D136 | `vix.hub` is the framework's own loop: one epoll or kqueue descriptor per thread, a self-pipe wake, a timer heap and an injected clock. |
| D137 | The hub is byte-oriented: a connection is a descriptor with a fixed read buffer, a bounded output queue and a close handshake; a slow peer is closed at the limit. |
| D138 | An SSE head is built by the runtime (`rt.sse_head`), never by a handler. |
| D139 | The three request slices can be handed to `Ctx` before the request; the contract is capacity, not length. |
| D140 | The request path borrows before it copies: the method is folded in a stack buffer, a static segment is matched on a view, and a header value is copied only when matched. |
| D141 | The application owns the optional hub: `App.hub` creates it once, `run` starts it, and `stop` closes it as part of shutdown. |
| D142 | The hub's default read buffer is 3072 bytes. |
| D143 | WebSocket is a plugin on the hub and owns the handshake and the framing; the connection is taken with `detach`, not `takeover`. |
| D144 | The hub's state is owned by the loop thread; a protocol hands it a connection with `Hub.post`, and `on_shutdown` runs before the close handshake. |
| D145 | The WS surface carries the handshake and the close: `WsRequest`, `close_code`/`close_reason`, a validated close code, and an oversized message as an error. |
| D146 | Blocking work runs on an application-owned bounded worker pool (`vix.pool`): `submit` never blocks, no handle, no cancellation, FIFO. |
| D147 | SSE on the hub is a plugin (`src/plugin/sse`), and a stream is a handle a handler sends events through. |
| D148 | A form is one accessor over both encodings (`Request.form() !Form`), cached on the request. |
| D149 | A group registers its own root with an empty target (`g.get('', h)`); the top-level router refuses one. |
| D150 | `Response.file()` sets the guessed MIME type at build time; an explicit header still wins. |
| D151 | The test client has an opt-in cookie jar, and `TestResponse.cookies()` always parses `Set-Cookie`. |
| D152 | The serializer lives in `src/adapter/kit` and is shared by every transport. |
| D153 | `url.local_path` is the redirect guard, re-exported as `vix.safe_return_to`. |
| D154 | `Request.target()` returns the raw origin-form target: the path and, when non-empty, `?` plus the query. |
| D156 | The test client can seed the cookie jar (`Client.set_cookie`), which turns the jar on. |
| D158 | The route table is a read-only snapshot of the registration and carries the method. |
| D159 | A dev error page shows the request identity and the near patterns of a 404, and says there is no stack trace. |
| D160 | A session is request-scoped state behind a `Store` interface, with a signed cookie store as the default and `Opts.secure` on. |
| D161 | CSRF is a token bound to the session, checked on every unsafe method, from a header first and a form field second. |
| D162 | Auth is a session id, an application-supplied loader and two middlewares — not a user table and not a generator. |
| D163 | Config is a convention, not a module: one `fn config() !vix.Options` per application plus `Options.from_env`. |
| D166 | A session id is a bearer token: random, deleted on rotation, swept when expired, `previous_secrets` for secret rotation, and `Vary: Cookie` on a session-dependent response. |
| D167 | `ws.broadcast` frames a message once and publishes it to a topic. |
| D168 | Static files are routes: `assets.mount` registers `GET`/`HEAD` `prefix/{*path}` and the router owns the matching; a miss is the mount's 404, and `assets.handler(prefix, opts, fallback)` is the SPA fallback primitive. |
| D169 | `Request.form_value` is the single-field fast path: a urlencoded body is scanned in place and only the matched value is copied; `FormValue{value ?string}` keeps absent (`none`) and empty (`some('')`) apart. |
| D170 | `src/plugin/` holds optional features that are neither a `vix.Middleware` nor a `vix.Server`: hub protocols and the static mount. `src/middleware/` and `src/adapter/` stay interface-specific; a root submodule is a standalone library. |
| D171 | A typed accessor answers a missing, empty or malformed client value with a 400 (`invalid_query`, `invalid_path`, `invalid_form`), not a 500. |
| D173 | `Request.client_ip()` answers the peer, the first untrusted hop of the forwarded chain, `X-Real-IP`, or `none` when the request has no peer at all. |
| D175 | Both event-stream helpers write `X-Accel-Buffering: no`, and a caller that supplies the header itself is refused. |
| D177 | A transport fills `RawRequest.remote_addr` whenever the peer is cheap to obtain — once per connection — and asks the kernel per request only on demand (`Options.trusted_proxy`). |
| D178 | The HTTP/1.1 parser fills `RawRequest` from read-buffer subslices in one pass, decodes chunked bodies in place under `max_body_size`, and refuses bare LF, folded lines, whitespace before a colon, and `Content-Length` with `Transfer-Encoding` before the chain. |
| D179 | The request-head scan is C in `src/http1/scan.h`: 16 bytes at a time with SSE2/NEON, a byte fallback, state passed and returned by value, refusal reason returned as a code; chunked decoding, body and interface stay in V. |
| D180 | `hub` exposes its watch seam (`Watch`, `EventFn`, `TimerFn`, `watch`, `unwatch`, `add_timer`, `now`) so a transport drives connections on the application's loop. Callbacks run on the loop thread and must not block; registrations use caller ids; timers cannot be cancelled and look the registration up. |
| D182 | A `File` body is copied by the kernel where available (`sendfile` on Linux/macOS via `src/socket_server/sendfile.h`), otherwise chunked read/write; a socket that stops mid-copy resumes where it left off so no byte is sent twice. |
| D184 | A taken connection is a `hub.Conn` exposing `fd()`, so `detach`ed connections attach to a hub loop and `src/plugin/ws` works; the worker unwatches the descriptor before returning. |
| D185 | `Limits.request_timeout` is off by default: zero means no deadline. The deadline only feeds `remaining()` and turns a late response into 504; a transport may pass its clock reading in `RawRequest.now`, otherwise the core reads it. The panic frame is one defer in `serve_into`, not a middleware. |
| D186 | `App.run` waits for a shutdown another goroutine started, bounded by `shutdown_timeout`, before returning; a `stop` before `run` is not waited for again. |
| D187 | A connection starts with its read buffer and no response buffer; the response buffer grows with answers. `Options.write_buffer` is the backpressure threshold, not a per-connection reservation; grown capacity stays with the connection. |
| D188 | A read buffer starts at 4 KiB and grows to the header/body ceilings; grown capacity stays with the connection; a caller-set `read_buffer` wins. |
| D189 | A taken connection is a view: it holds a pointer to the accepted `net` connection and lives inline, so no allocation or second socket struct. Accepted sockets are non-blocking; a taken connection's `read` uses `net`'s 30 s timeout, while the transport uses raw `recv`/`send`. |
| D193 | Dynamic JSON documents stay in `vix.jsondoc` and own every value: `parse` copies each string (decoded when escaped) and each number's text into its own buffer; `Doc.encode` writes without reading input bytes. |
| D194 | `vix.html_escape` escapes `&`, `<`, `>`, `"`, `'` in one scan, uses `&#34;`/`&#39;`, and returns input unchanged when clean. |
| D195 | `vix.middleware.gzip` compresses eligible in-memory bodies ≥256 B with a compressible content type (`text/*`, JSON, JS, XML, SVG) when `Accept-Encoding` allows gzip, honours q-values and `x-gzip`, sets `Content-Encoding: gzip` and adds `Vary: Accept-Encoding` to compressible responses; it skips already-encoded, binary, file, stream and bodyless responses. |
| D196 | `vix.jsondoc` is the standard dynamic JSON document model: import it, read the body, parse with `jsondoc.parse`, edit `Value`s, respond with `Doc.encode`; the root does not import it. |
| D197 | The transport owns `Date`: it writes one IMF-fixdate line from a per-worker `kit.DateCache` refreshed from the loop clock at most once per second; handler `Date` is ignored. `kit.Head` carries the line, `write_response_dated` writes it, `write_response` stays undated for in-process callers. |
| D199 | In-memory bodies can be built in a reusable byte buffer: `Body.Bytes`, `Response.body_buf`, `Response.json` via `json2.encode_append`, `bytes(produce)`/`html_bytes(produce)`; the serializer copies `Text`/`Bytes` in one pass, `snapshot` materializes `Bytes` as `Text`, and gzip/logger/assets handle both. The body is finished when the handler returns. |
| D202 | A handler starts a graceful shutdown with `App.request_stop()`, which runs `stop()` on a goroutine of its own and returns immediately; `App.stop()` waits for in-flight work and must be called from outside the request it drains. |
| D203 | `Options.body_buffer_max` caps a retained `Bytes` body buffer: the worker drops the buffer when its capacity is above the limit after the response is built. Zero resolves to 256 KiB; a negative value fails `App.run`. A producer that knows the size reserves it with `out.ensure_cap`. |
| D204 | Hub and WebSocket keep per-connection buffers reusable and allocate nothing per frame: `Client` stores output in one byte buffer with a sent offset and a reusable write-length queue, `Ws` builds frames into a reusable buffer, and the wake pipe drains into a stack buffer. |
| D205 | Per-connection callbacks use plain functions and `Handler.data` instead of closures; `Ws` releases its buffers, request snapshot strings and itself after `on_close`. `HubOpts.on_conn_close` lets the transport release a detached handle after the hub closes its descriptor. |
| D206 | `Response.text` and `Response.html` accept any type with `str() string` and call `str()` themselves; a `string` argument is used as-is because `string.str()` clones it. Other response methods keep `string` parameters. |
| D207 | `query_i32`, `query_i64`, `param_i32` and `param_i64` parse raw query/path bytes in one pass without decoding or copying the value; `%XX` and query `+` are decoded on the fly, and missing digits, trailing bytes, underscores and signed overflow are rejected with the 400 of D171. |
| D208 | Typed integer accessors spell their width: `query_i32`/`query_i64`, `param_i32`/`param_i64`, `form_i32`/`form_i64`; each returns the named type and rejects values outside its range. |
| D209 | Typed accessors cover unsigned and floating-point values with explicit widths: `query_u32`/`query_u64`/`query_f32`/`query_f64`, `param_u32`/`param_u64`/`param_f32`/`param_f64`, `form_u32`/`form_u64`/`form_f32`/`form_f64`. Unsigned values reject signs; floats use strict finite decimal syntax, reject underscores, NaN/Infinity and f32 overflow. |
| D210 | `form_str` returns one form field as a decoded string, mapping absent and empty to `''` and propagating body errors; `form_value` remains the strict lookup that distinguishes `none` from `some('')`. |
| D211 | `Request.body_i64` parses the request body strictly as a signed 64-bit integer, trimming surrounding ASCII whitespace, consuming the body like `body_str` and returning `400 invalid_body` for an empty, malformed or overflowing body. |
| D213 | `Middleware` is a factory `fn (app &App) Layer`; `Layer` is `fn (next Handler) Handler`. `App.use`, `Group.use`, `Router.pipeline` and route middleware call the factory once per installation at registration with the owning `App`. A standalone `new_router()` has no `App`: stateless middleware wrapped with `vix.middleware(layer)` works there, while an app-aware factory requires an `App`-owned router. `gzip.new()` takes no app and registers its scratch inside the factory. |
| D214 | A hub pool is a set of independent `hub.Hub` loops in one process, created by `hub.new_pool` (`HubOpts.workers`; zero means one per CPU, one keeps the single-loop path). Each loop owns its backend, wake pipe, timer heap, connection map and subscription map; there is no global state. `App.hub` returns a stable `&hub.Pool`, and `src/plugin/ws` and `src/plugin/sse` attach through it. |
| D215 | The transport shares the application's hub pool when `App.hub` created one: its workers are the pool's loops, so HTTP and WebSocket connections use the same event loops. `Ctx.serving_loop()` exposes the transport loop, `ws.new(handler)` attaches through `Hub.post` (D255), and loop-owned writes are flushed in the same turn. `Ws` write methods are loop-thread only; a cross-thread send uses `ws.broadcast` or `Client.write`. |
| D216 | `HubPreparer` is the optional transport hook `App.run` calls before starting the hub thread; the transport binds its listeners and creates its workers there. `Pool.publish` copies the topic and payload once into a shared `Publish` with an atomic reference count; the last loop to deliver frees the copy. |
| D217 | Hub and WebSocket memory ownership is explicit across threads and GC: topic strings are cloned once into `Client.topics`/`Hub.topics` and freed before their map entries are deleted; `Ws` shares a per-route, per-loop atomic fragment budget (`ws_held_max = 64 MiB`); `Client` keeps a loop-owned output queue beside the lock-protected external queue. |
| D218 | `vix.plugin.ws.WsHandler` is `@[params]`: its callbacks and options are passed as named arguments to `ws.new` and `ws.new_on`; a handler with no callbacks can be passed as `ws.new()` or `ws.new_on(loop)`; a `WsHandler{}` literal remains valid. |
| D219 | `jsondoc.Doc` is reusable: `Doc.parse` fills an existing document and keeps its buffers, `Doc.encode_append` appends into a caller's buffer, `Doc.reset` clears the document and keeps the buffers, and `Doc` implements `vix.Resettable` structurally. |
| D220 | Transport connection registration ids set the high bit (`1 << 63`), keeping them out of the range the hub allocates to its clients from the pool counter. |
| D221 | The transport asks for a 4 096-entry listen backlog instead of the V default of 128; the kernel caps it at `somaxconn`. |
| D222 | A zero worker count resolves from the process affinity mask (`sched_getaffinity` on Linux, covering `taskset` and cgroup cpuset), falling back to `runtime.nr_cpus()`; an explicit `Options.workers` or `VIX_WORKERS` wins, and `App.run` resolves the count once. |
| D223 | `Limits.max_concurrent` is removed: the transport's worker pool is the concurrency bound, while in-process `serve` has no core limit and load shedding belongs in middleware. |
| D224 | Request scratch is a per-task lease from a thread-safe `ScratchPool` instead of a process-wide leased slot or a per-lane store; `core_setup` enters the store for one request and leaves it on return, and a task without a pool gets a temporary store. Persistent scratch values live on the ordinary heap. |
| D225 | The core keeps no per-request counter, mutex or RMW on the hot path. The transport owns every request and connection task and proves quiescence by joining them: `Server.shutdown(timeout)` stops accepting and waits for owned tasks, returns success only when quiescent, and returns a timeout error otherwise. `App.stop` computes one deadline, passes the remaining time to the transport, then `settle` closes detached connections, stops the hub, awaits detached handlers, stops services (D279) and closes the worker pool inside that same deadline. A repeated `App.stop` returns the recorded timeout error of the first attempt. Direct `serve`/`serve_into` calls are caller-owned. |
| D226 | `Options.max_conns` defaults to `0`, meaning unlimited; a negative value resolves to `0`. Only a positive limit keeps the connection counter: the accept path reserves a slot with one atomic add-first operation and rolls it back on overflow; the worker releases the slot after recycling. `Server.live()` reports zero when unlimited. |
| D227 | Native TLS runs on the transport event loop with mbedTLS 3.6.6: TLS 1.2 and 1.3 with AEAD-only suites, ALPN configured by the transport, certificate and key loaded once per worker (no reload, session tickets and early data disabled), non-blocking `WANT_READ`/`WANT_WRITE` state with `header_timeout` for the handshake and `idle_timeout` after it. On Linux, TLS 1.3 AES-GCM/ChaCha20 installs kTLS TX/RX and falls back to mbedTLS when the kernel lacks kTLS, the version/suite does not qualify, or `VIX_NO_KTLS=1`. Takeover/detach moves the session; `Stream` and `File` bodies use TLS-aware writes; a failed TLS write closes the connection. `App.run` serves one or more transports with one signal watcher, one resolved `Options`, one shutdown deadline and parallel shutdown. |
| D229 | `App.run(servers ...Server)` accepts one or more transports, so `app.run(plain, tls)!` launches a multi-listener application and a single-adapter call keeps the same form. `App.run_servers` is removed. |
| D232 | `GzipOpts.scratch_buffer_max` caps the per-lane `Bytes` output buffer gzip keeps between requests: zero means unbounded and is the default, a negative value is rejected by `new`, and `CompressorScratch.reset` drops the buffer when its capacity exceeds the limit. It is separate from `Options.body_buffer_max`. |
| D233 | On Linux each worker accepts on its own hub-watched `SO_REUSEPORT` listener (backlog 4096), accepts a bounded batch of 64, uses `accept4` with `SOCK_NONBLOCK \| SOCK_CLOEXEC`, sets `TCP_NODELAY` before attach, and formats the peer IP from the accept sockaddr (no per-connection `getpeername`). Transient accept errors retry with bounded exponential backoff as a hub timer; a connection refused by `max_conns` gets a best-effort non-blocking 503. On platforms where `SO_REUSEPORT` does not balance (macOS), one blocking listener and a round-robin accept loop with a per-worker queue are kept. |
| D234 | `-prealloc` and the request-arena/heap-scope machinery are removed from `vix`: every build allocates on the ordinary heap, `Ctx` has no heap scope, and `src/adapter/kit` has no arena API. A compile-time guard rejects `-prealloc` with `vix: -prealloc is not supported; build without -prealloc`; release helpers are no-ops in GC builds and explicit frees only in no-GC builds. |
| D235 | A lane lends byte buffers instead of keeping them per connection: each logical lane owns a `BytePool` for read buffers and one for output buffers; request scratch is task-leased (D224, D253). An idle connection holds no read/output buffer and no per-request context value; `Ctx.clear_after_response` drops the response body, cached request strings, form, raw pointer and borrowed slices. Each pool caps retention at 512 KiB (at most 1 MiB per lane); finished connection objects are pooled up to 256 per lane. |
| D236 | Several servers can share one hub loop. Each loop keeps a `LoopState` with one worker slot per server worker; registration ids keep the high bit, encode the slot in bits 43–62 and the connection number in bits 0–42, with the listener using connection number 0 and connections starting at 1. `close_all` stops only a loop the worker owns; a shared loop is stopped by `App.settle` after every server has drained. |
| D237 | HTTP/1.1 validates the request head strictly before dispatch: exactly one non-empty `Host` matching the RFC 3986 host allowlist; absolute-form target normalized to path/query with its authority as host (empty authority refused); method must be an RFC 9110 token; target must be visible ASCII; reject NUL and bare CR; an overflowing chunk size is 400; `Expect: 100-continue` receives `HTTP/1.1 100 Continue` before waiting for the body unless the body is already complete or over `max_body_size`. |
| D239 | `vix.middleware.gzip` sends the original body when the gzip stream would not be smaller; a rejected compression keeps `Vary: Accept-Encoding` but adds no `Content-Encoding`. |
| D240 | `GzipOpts.level` defaults to 4: the range stays 0..9 with zlib-like meaning, but the tuned default is the level 4 profile rather than the deeper level 6. |
| D242 | The request body exposes a concrete `BodyReader` (no interface box or heap allocation for a buffered body), `Request.body_bytes() ![]u8` (a buffered body is a view of the adapter buffer; a streamed body is read under `max_body_size` into a request-owned buffer), and `body_str()`/`body_reader()`/`body_bytes()` share one body source and `body_taken`. The response exposes a request-scoped `BytesView` via `Response.bytes_view(data []u8)`. Borrowed views live only for the request: the transport must send or copy them before returning to the event loop, and nothing may retain a borrowed slice in a connection, hub or scratch store. |
| D243 | `BytesView` carries its borrowed pointer and length inside the variant (private fields) and exposes `BytesView.bytes() []u8`; `Response` has no side fields for the view and `Response.view_bytes()` is removed. `Response.bytes_view(data []u8)` is the only constructor; the borrowed lifetime contract of D242 is unchanged. |
| D244 | The transport retains a released read buffer up to `max(read_buffer, 128 KiB)` in its lane pool instead of dropping anything above `read_buffer`; the pool's 512 KiB byte budget per lane still bounds retention, and idle connections still hold no buffer. `grow` jumps directly to the declared body end for a non-chunked `Content-Length` request up to the keep cap, then doubles; headers and chunked bodies double from the start. |
| D245 | The transport has an optional OpenSSL userspace TLS backend selected at compile time with `-d vix_openssl`; the default build stays on bundled mbedTLS with the Linux kTLS path. Both backends share the listener contract: TLS 1.2/1.3, AEAD-only suites, ALPN, certificate and key loaded once per worker, session tickets and early data disabled, non-blocking `WANT_READ`/`WANT_WRITE`, timeouts, reference-counted per-worker `TlsConfig`, and the same takeover/detach/stream/file behaviour. The OpenSSL backend keeps one `SSL_CTX` per worker, ignores `SIGPIPE`, and never installs kTLS. |
| D246 | `vix.middleware.gzip` keeps the pure-V RFC 1951/1952 encoder: four-byte hashing with the hash table sized to the chunk, lazy matching with `search_depth`/`nice`/`lazy`/`good`/`max_insert` profiles, a packed `u32` token sequence, a raw-pointer 32-bit-at-a-time bit writer, in-place Huffman length construction, canonical codes from a byte-reversal table, slice-by-16 CRC-32, and reusable per-lane tables. Levels 0..9 keep their range and level 4 stays the default; there is no dependency, C helper, global state or cached response. |
| D247 | Hub timers run on a monotonic nanosecond clock: `HubOpts.now`/`Hub.now()` return `time.sys_mono_now()`-style ns, `add_timer` deadlines and durations are ns, and transport timers convert their `time.Duration` with `duration_ns`; the wall clock stays only in the `Date` header cache. Linux waits with `epoll_pwait2` and a `timespec` timeout, falling back per loop to `epoll_wait` with a ceil-ms timeout on `ENOSYS`/`EPERM`; BSD/macOS pass a `timespec` to `kevent`. `fire_timers` removes each timer from the heap before its callback runs, and timers carry the hub's turn epoch. |
| D248 | The WebSocket handshake and churn path allocates only the `sha1.Digest` internals on the default path (plus the `Origin` string when a `check_origin` callback is configured): key validation, accept digest and `101` head stay on the stack, and subprotocol offers are matched without copies. `WsHandler.capture_request` defaults to false; an opt-in snapshot owns deep copies. `Ws.pending` starts empty and grows only for a split frame; `Ws` objects are reused from a per-route, per-loop bounded free list and fully reset before attach. The transport copies the accepted peer into an inline `[46]u8` buffer and exposes `RawRequest.remote_addr` as a zero-copy view for the connection lifetime. |
| D249 | `viper` is removed and the transport is split into three modules: `vix.socket_server` (listeners, hub loops, TLS/ALPN, buffers, timeouts, lifecycle, protocol seam; no HTTP), `vix.http1` (HTTP/1.x parsing, framing, upgrades, takeover) and `vix.http2` (HTTP/2 frames, HPACK, streams, flow control, transports). Dependency direction is `http1`/`http2` → `socket_server` → `vix`; `http2` may import `http1` for the HTTP/1.1 fallback and h2c Upgrade, while `http1` never imports `http2`. Earlier decisions naming `viper` are superseded in their module-name/location clause only; their behaviour stays unless another row supersedes it. |
| D250 | `socket_server` listener addresses are `Address = Tcp \| Unix`: `Tcp{host, port}` (`port` 0 for an ephemeral port) and `Unix{path}`. TCP uses non-blocking close-on-exec sockets, `SO_REUSEADDR`, `SO_REUSEPORT` per worker where the platform balances connections, backlog 4096, and per-worker accept on loops; platforms without balanced `SO_REUSEPORT` keep one listener with a non-blocking accept loop and handoff queue. Unix uses `AF_UNIX`/`SOCK_STREAM`, non-blocking close-on-exec, fails if the path exists unless `unlink_existing` is set, removes only a socket path it created on shutdown, and reports parent-directory errors. Unix peers have no IP (`client_ip()` returns none and trusted-proxy headers are not used); `bound_addr()` reports the resolved TCP host:port or Unix path. `Options` accepts one or more listener addresses. |
| D251 | `socket_server` owns a `Protocol` connection seam (open/read/write/timeout/close) and knows no HTTP parser or serializer. TLS ALPN is a configured list; both mbedTLS and OpenSSL select from it and expose the negotiated protocol. On a mixed TLS listener `h2` selects `http2` and `http/1.1` or no ALPN selects `http1`; on plaintext the client preface selects h2c prior knowledge, otherwise HTTP/1.1. `http1` detects `Upgrade: h2c` with valid `HTTP2-Settings`, answers `101`, and hands the connection and buffered bytes to `http2` with the original request as stream 1. |
| D252 | `vix.http2` is an own dependency-free V implementation of frames and HPACK: no `net.http`, `net.websocket`, `net.ssl` or `compress.huffman` import; RFC tables are module data, HPACK uses static tables and a flat decode table without runtime construction. It supports full multiplexing, per-stream and connection flow control with blocked DATA queues, SETTINGS/PING/WINDOW_UPDATE/RST_STREAM/GOAWAY/CONTINUATION, trailers, header/body limits, streaming request bodies and `Stream`/`File` responses without blocking the connection loop. Stream takeover/detach returns a stream-scoped `vix.Conn` (END_STREAM/RST_STREAM on close), never the multiplexed socket. HTTP/2 request headers are validated per RFC 9113 and mapped to `RawRequest`; each stream decodes into its own request buffer. |
| D253 | `Ctx` stays a request-scoped value with `req`/`resp` halves and contains no thread, worker, loop or lane identity. A request task owns its `Ctx`, `RawRequest`, backing arrays, body/response buffers and scratch lease; the per-worker seeded arrays and lane ownership of D224/D235 are replaced by per-task ownership with a thread-safe scratch lease pool (or allocation when empty), returned after the request. `ScratchStore.enter`/`leave` remains per task and is never shared by concurrent streams. HTTP/1 may borrow the connection read buffer; HTTP/2 decodes headers and copies request data into the stream's request buffer. Body and response waits are task waits behind an executor/task seam, not blocks of the connection loop. Multiplexing metadata lives in `http2.Stream`, not `Ctx`. |
| D254 | HTTP/2 receive flow control is consumer-driven: a DATA frame is queued only while the stream body is below `Limits.max_body_size`, and stream plus connection WINDOW_UPDATE credit is returned when the handler reads those bytes, when the frame is discarded, or when the stream closes. A slow or non-reading handler therefore applies backpressure instead of growing the queue. Malformed peer behavior is a stream error where RFC 9113 permits it; GOAWAY from the peer is accepted without closing while PING still gets an ACK, and a plaintext line with three fields and no HTTP/1 version is routed to HTTP/2 so an invalid preface yields GOAWAY(PROTOCOL_ERROR). Takeover read and write timeouts are enforced. |
| D255 | M:N readiness: a connection loop is one logical loop task per worker and is never run concurrently, while request tasks and detached handlers may migrate between OS threads. Task creation goes through the core `vix.TaskExecutor` seam (`vix.Task` is a `run()` interface, not a per-task closure; `vix.ThreadExecutor` is the default, injectable through `http2.Options.executor`); `rt.serve` uses the same default, and `H2Stream` and `rt`'s detached task context implement `Task` directly. A request task owns its `Ctx`, body/response buffers and scratch lease; HTTP/2 request metadata is immutable after stream start and shared stream state is accessed under `H2Conn.mu`; `run_stream_task` finishes or resets the stream in an unconditional cleanup path (`abort_task` sends `RST_STREAM(CANCEL)` for an incomplete response). Loop-owned `socket_server.BytePool`, `Connection`, TLS and `H2Conn` state are never borrowed by request tasks; `Ctx.serving_loop()` remains loop-affine and WebSocket attach from a request uses thread-safe `Hub.post`. HTTP/1 stays inline on its loop and may borrow the connection read buffer. |
| D256 | Public server API: `socket_server.TlsConfig{cert, key, alpn}` groups TLS settings under `socket_server.Options.tls`; `http1.new(opts socket_server.Options) &http1.Server`; `http2.Options` embeds `socket_server.Options`, so transport fields are written at the top level and HTTP/2 fields stay protocol-specific; `http2.new(opts http2.Options) &http2.Server`; `socket_server.new(opts, factory) &socket_server.Server`. Concrete `Server` types expose `bound_addr()` and `live()`, while `new_server` is internal. `TlsConfig.alpn` defaults to `['http/1.1']` for the transport and `['h2', 'http/1.1']` for a TLS-enabled `http2` when empty; `alpn` without `cert`/`key` is rejected. |
| D257 | `vix.Options.addr`, `VIX_ADDR` and `App.listen` are removed: the listener address belongs only to the transport constructor (`listen []Address` for `socket_server`, `http1` and `http2`). `vix.Options` carries only application and deployment settings, and `from_env` reads `VIX_BASE_URL`, `VIX_ENV`, `VIX_WORKERS` and `VIX_SHUTDOWN_TIMEOUT`. |
| D258 | `HEAD` is routed to the `GET` route of the same path unless an explicit `HEAD` route is registered: `Options.head_to_get` defaults to enabled when unset, `head_to_get: false` disables the fallback, and a 405 or automatic `OPTIONS` `Allow` lists `HEAD` with `GET` only while the fallback is enabled. The dispatcher matches `.head` first and falls back to the `.get` trie result; the transport keeps the head-only body rule of D85. |
| D259 | `vix.middleware.security_headers` writes `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` and `Referrer-Policy: strict-origin-when-cross-origin` by default, and opts into `Content-Security-Policy`, `Permissions-Policy` and `Strict-Transport-Security` through `SecurityHeadersOpts`. It validates values at startup, writes and commits the headers before `next`, so handler errors, panics and 404s keep them, and leaves HSTS off by default because it only protects a TLS deployment. |
| D260 | `vix.middleware.rate_limit` is a fixed-window limiter keyed by `Request.client_ip()` by default or by `RateLimitOpts.key`, with a monotonic nanosecond clock (`RateLimitOpts.now` for tests), a `RateLimitOpts.max_keys` bound (expired entries removed first, then the entry closest to its reset), and a mutex around the map. Every answer carries `RateLimit-Limit`, `RateLimit-Remaining` and `RateLimit-Reset`; a request over `limit` gets a 429 `rate_limited` with `Retry-After` before the handler runs, and the headers are committed so they survive the error renderer. |
| D261 | `vix.middleware.trailing_slash` redirects a non-root path to its canonical form with `TrailingSlashOpts.mode` (`.remove` default, `.add`) and `status` (default 308, allowed 301/302/307/308), preserving the raw query string and sending no body. It is installed with `App.use`, normalizes every origin-form path it covers including unknown ones, and never redirects `/`; a path that is not origin-form (does not start with a single `/` or contains a backslash) is left to the router so `Location` can never be a network-path reference. |
| D270 | Optional containers work in every binding path: query/form bind `?Struct`, `?[]T`, `[]?Struct` (indexed keys) and `[]?Scalar` (repeated keys); optional empty strings/arrays count as empty for `RequiredIf`, matching `Required`. Cached `Pattern` entries hold a compiled `regex.RE` behind a per-entry mutex because V's `match_string` mutates regex state and is not safe to share concurrently. JSON key unescaping combines UTF-16 surrogate pairs before UTF-8 encoding. |
| D273 | OpenAPI lives in `vix.plugin.openapi` and is schema-driven, with the whole document described in one place. Routers register only method, handler and optional name and carry no OpenAPI metadata. `Doc` is bound to the app in `new(app, DocOpts)`; a generator `fn (mut Doc, vix.RouteInfo) !` describes one route and calls `Doc.operation(route, OperationOpts)`. `Doc.generate[T](target, generator)` attaches a generator by enum member or non-empty string route name through `App.route_for[T]`; `Doc.generate_at(method, path, generator)` attaches it to an anonymous route; `Doc.skip[T]`/`Doc.skip_at` exclude routes; `DocOpts.allow_undocumented` permits routes left out on purpose. `Doc.build()` is strict: every non-skipped route must be documented, and stale operations, duplicate operationIds, duplicate normalized method+path, conflicting request or response variants and invalid metadata fail. `Router.route_for[T]` and `App.route_for[T]` replace `pattern_for[T]`; `App.base_url()` supplies the default server when no explicit servers are passed. The document covers OpenAPI 3.1 info, servers with variables, tags, external docs, security schemes and requirements, query/path/header/cookie parameters, multiple request media types, response variants with integer, `default` and `NXX` status keys, response headers, and schema overrides through `doc.schema[T](SchemaOpts)`. Output is JSON only; callbacks, webhooks and links are out of scope. |
| D276 | Ranged `File` edge fixes: an overflowing decimal bound in a request `Range` saturates at `i64` max, so an overflowing start is unsatisfiable (`416`) and an overflowing end or suffix clamps to the representation; `FilePlan.unsatisfiable` marks a `416` generated from a request range so a handler-chosen `416` keeps its File body and content type across HTTP/1 and HTTP/2. `File` streaming seeks once and reads sequentially. |
| D277 | The range policy is shared by HTTP/1 and HTTP/2: a handler-set `Accept-Ranges` header is preserved without duplication, and a value other than `bytes` (case-insensitive) leaves a request `Range` unanswered. `kit.plan_file` reads `Range`, `If-Range`, `ETag` and `Last-Modified` as borrowed header views so a file response copies no header strings. |
| D278 | The legacy `fasthttp` adapter `vix.adapter.fast` is removed from the repository together with its tests, benchmarks and parser comparison; `http1` and `http2` are the supported transports and the `vix.Server` seam remains for applications and tests. The shared range planner, `FileRange`, `File.range`, `Response.file_range`, HTTP/1 sendfile slices, HTTP/2 parity, `Accept-Ranges` policy, pooled sendfile fallback and borrowed range-header views remain. A request `Range` is honoured only for `GET` and `HEAD`; a malformed `Range` is ignored; a valid but unsatisfiable range, including any valid range on an empty representation, answers `416`; a handler-set `206` must carry a non-empty slice. |
| D279 | `App.services(list ...Service)` registers background services before `run`; `Service` is `name() string`, `start() !` and `stop(timeout time.Duration) !`. Names must be non-empty and unique; `run` rejects an empty or duplicate name before starting anything. `run` starts services in registration order after the hub loop starts and before any transport accepts; starting a service is serialized with shutdown. A failed or panicking `start` makes `run` fail, stops services already started in reverse order and does not start later ones. `start` has no deadline. `stop`/`settle` stops started services in reverse registration order after the transport, detached connections and the hub have stopped and before the worker pool closes, passing the remaining shared `shutdown_timeout`; every `stop` runs under a recover frame and a bounded wait, every started service is stopped even when one fails, failures are collected, and a repeated `stop` returns the recorded shutdown error. |
| D280 | vix is a thin HTTP framework. The core holds generic request/response, routing, middleware, errors and lifecycle; transports live in `src/socket_server`, `src/http1` and `src/http2`; `src/plugin/` holds optional protocols and schema-driven features without application policy; `src/middleware/` holds request/response layers; a submodule under `src/` is a standalone library over vix; `examples/` holds application recipes. A new capability enters core or `src/plugin/` only with a named consumer, no domain policy and a fit with the existing seams; otherwise it stays an example or a separate library. Channels, presence and rooms are application recipes shown in `examples/chat`; jobs is a separate library over `vix.pool`. |
| D281 | `ROADMAP.md` is retired. Release history lives in `CHANGELOG.md`, decisions and measured facts in `SPECIFICATION.md`, and the gate and process in `CONTRIBUTING.md`. Deferred roadmap items are not planned: route generators, template helpers, partial hijack, a job queue in vix, channels/presence, `Pool.pending`, the `nethttp` adapter, per-route body limits and router-memory work; R9 remains the known M:N risk. |
| D282 | Superseded decisions and obsolete measurements are pruned from this document instead of keeping marker rows; retained ids stay stable and are never reused. Removed rows remain in git history, and historical ids cited by older notes are mapped at the top of sections 1.2 and 2. A new decision is a new row. |
| D283 | `Response.delete_cookie(name, opts CookieOpts)` expires a cookie with an empty value and `Max-Age=-1`, taking `path`, `domain`, `secure`, `http_only` and `same_site` from the options so a deletion matches the cookie's attributes; `Request.cookie_opt(name) ?string` keeps an absent cookie (`none`) apart from an empty value (`some('')`), and `Response.header_values_custom(name)` is the string-name form of `header_values`. |
| D284 | `Options.trusted_proxy` is `?[]string`: `none` preserves the configured list, an explicit empty slice clears it and a malformed entry still fails `run`; `Options.from_lookup` also rejects a negative `shutdown_timeout` written in code, not only one read from the environment. |
| D285 | `Response.redirect_with(status, url)` builds a redirect with a caller-chosen status and no body, with `redirect` delegating to it; `App.use` returns `&App` and `App.routes` returns `!&App`, so application setup chains like the other builders. |
| D286 | Correctness fixes: signed session cookie fields are validated as base64url before decoding, response header rewrites stay inside a malformed `headers` block without CRLF, `find_cookie` trims spaces and tabs around names, the multipart and urlencoded key scans share one scanner, and `http1` reuses `vix.header_values` and `vix.url.local_path` instead of private copies. |
| D287 | Correctness and API cleanup: custom response header names must be HTTP tokens and transport headers are skipped before value validation; cookie/header names share `internal/http.is_token`; chunked request bodies keep an encoded ceiling of `max_body_size + max_header_size + 16` and compact consumed chunk framing, so framing overhead does not count as body; `trailing_slash` percent-decodes the path before the `local_path` guard (extending D261); session TTLs below one second are errors, `MemoryStore.new` returns `!`, and the revoked-signature map is hard-capped at 256; an HTTP/2 `Stream` without a producer is a 500 before headers, and `send_headers` unlocks on encoder errors; WebSocket close reasons are owned in private storage so the public `close_reason` is safe to overwrite; `auth.logout` rotates the CSRF token; `HEAD` of a `Stream` omits `Content-Length`; static assets skip encoders for `HEAD`, release encoder buffers, and expose `Response.not_modified`; `Response.close_connection`/`closes_connection` and `HeaderName` additions (`Age`, `Content-Disposition`, `Expect`, `If-Match`, `Pragma`, `TE`, `Trailer`) round out the response API; `Response.text`/`html` share one body setter. |
| D288 | HTTP/2 correctness and request-lifetime hardening: a received GOAWAY records `last_stream_id` and refuses streams above it with REFUSED_STREAM; accumulated HEADERS/CONTINUATION fragments are bounded before decoding and fail with ENHANCE_YOUR_CALM; request headers reject duplicate/empty `host`, require `:authority` or `host`, reject a mismatch and non-token `:method`/`:scheme`; h2c upgrades strip HTTP/1 connection-specific headers and replace framing with a canonical `Content-Length`; response headers are validated and invalid ones downgrade to a 500 before headers are sent; `Response.closes_connection` parses the `Connection` close token and `close_connection` appends only when it is absent; every request-data accessor enforces the expired-request guard; `Request.cookie_opt` borrows the `Cookie` header and copies only the matched value; stream teardown uses one `H2Stream.can_close` predicate; `H2StreamConn` reuses one body reader. |
| D289 | URL and HTTP/2 follow-up: `vix.url` exposes the canonical `percent_decode`, `parse_query`, `parse_int`, `parse_uint` and `parse_float` primitives; request accessors borrow adapter bytes through wrappers over them and `src/plugin/validate` reuses them instead of local copies, and `src/url.v` no longer calls `malloc_noscan` directly. HTTP/2 body and flow-control waits use connection waiter channels with a timed `select` instead of a 1 ms polling sleep; internal frame serialization failures are logged and close the connection instead of being dropped; a reused `Ws` is reset by replacing the whole value before attach. |
| D290 | Sources live under `src/` as one module (`module vix`), declared by `base_url: 'src'` in `v.mod`; submodules live under `src/` and keep the dependency direction inward; `vix/alias.v` aliases the import path `vix` to `@VMODROOT/src`, so the checkout name does not matter. |

---

## 3. Open questions

None. A new decision is a new row; an old one is superseded by a new row and then pruned under
D282.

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
| `fasthttp` as the only backend, batteries included | rejected | D2, D5, D278, D280 |
| Flat edge list, per-route body limit, `pool.pending`, green threads, `nethttp` adapter | not planned | D82, R9, D281 |
| Route generators, template helpers, partial hijack, job queue, channels/presence | not planned in vix | D280, D281; channels/presence is a recipe in `examples/chat`, jobs is a separate library over `vix.pool` |

---

## 5. Risks and known gaps

Severity: **H** can force an architectural change, **M** costs rework, **L** is an annoyance.
Every risk that was open during the build is closed here with its state at 0.6.0; a new one
starts a new row.

Closed: R1 (D54), R2 (D93, E75), R3 (the `unsafe` is two functions in `src/state.v`, and no V GC
mode moves an object), R5 (the DX story is pipelines, typed errors, the test client and `ctx.*`
sugar; manual parsing stays, D25), R6 (D158), G1 (D78), G2 (D76, E105), G3 (D106), G4 (D85),
G5 (D258), G6 (D70, D88), G7 (D261), G8 (D36). R7 and R8 are retired with the backlog (D281).

R4, the surface of "core only" (D5), is settled by measurement instead of a budget: 8731
lines in the root module under `src/` and 39 929 across every non-test V source (excluding
`examples/` and `benchmarks/`), in 35 module directories including the `src/` root and the
empty `vix` alias that the root does not import. A program that imports `vix` links the root
module and nothing else, so D5 holds for the dependency graph; the line count is what the
middleware a release has to ship costs, and each package is an opt-in import. The counts are
`wc -l` over `rg --files -g '*.v' -g '!*_test.v' -g '!examples/**' -g '!benchmarks/**'`.

| # | Risk | Sev | State at 0.6.0 |
| --- | --- | --- | --- |
| R9 | A future M:N scheduler breaks every per-thread assumption at once | H | mitigated by D255: `Ctx`/`RawRequest`/scratch are task-owned, the core `TaskExecutor` seam is shared by HTTP/2 and `rt`, stream cleanup runs on panic/cancellation, and WebSocket attach no longer assumes the loop thread. Remaining before a core M:N executor: replace deadline polling (`time.sleep` in `H2BodyReader`/`send_data` and shutdown waits) with scheduler-aware timed waits; copy HTTP/1 request bytes if HTTP/1 handlers are ever offloaded; keep `socket_server` read/output pools loop-owned and shard them only if a loop can run concurrently on two threads (D253). |
| R10 | `-prealloc` is unsupported on the kqueue backend | M | closed by D234: vix no longer supports `-prealloc` in any transport |
| G5 | `HEAD` is not routed to the `GET` route of the same path | L | closed by D258: `HEAD` falls back to `GET` by default and `Options.head_to_get: false` opts out; the transport half is D85 |
| G7 | Trailing-slash redirect defaults | L | closed by D261: the opt-in `vix.middleware.trailing_slash` redirects to the canonical form, not a router default |
| G9 | An around middleware cannot change the status of a started `Stream` | L | open: documented; once the stream head is written the status is fixed |
| G10 | A library that lazily initialises a process-global inside a request allocates it in the arena, which `-prealloc` frees | M | closed by D234: vix has no request arena, so a lazy process-global is ordinary heap state |
