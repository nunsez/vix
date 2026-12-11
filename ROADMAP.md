# vix — Roadmap

Sequential plan from an empty repository to `v0.1.0`. The order is phases 0–7c, then M5
(phases 8–10) for long-lived connections, then the release (phase 11); M6 (phases 12–13), the
own transport, follows the release.

Decisions are referenced as `D*`, measured facts as `E*`; both live in `SPECIFICATION.md`.

## Progress

**100 tasks** across 6 milestones and the release. Ticking a box is the only status tracking
this project has: update it in the same commit that completes the work — a box ticked without
a green gate is a lie. `[x]` is done, `[~]` is deferred with no date, `[-]` is removed or
superseded (kept for history), `[ ]` is open.

The public API was revised after phase 5: the response lives in `Ctx` and a handler returns
`!` instead of a value (D92), and the `reuse_ctx` knob is gone (D93). Where a task below
describes the earlier shape, `SPECIFICATION.md` is normative.

| milestone | phases | tasks | what it unlocks |
| --- | --- | --- | --- |
| M1 Foundations | 0–1 | 15 | types, `Ctx`, `Response`, middleware — everything compiles and is unit-tested |
| M2 Routing | 2–3 | 11 | URLs, named routes, groups, controllers, pipelines |
| M3 Serving | 4–5 | 19 | `App`, limits, test client, real HTTP over fasthttp |
| M4 Product | 6–7b | 27 | middleware, request body, examples, docs, benchmarks, hot-path allocations |
| M5 Long-lived connections | 8–10 | 13 | WS, SSE without a worker, custom protocols, one reactor |
| Release | 11 | 3 | API review, changelog, tag |
| M6 Own transport | 12–13 | 7 | adapter kit, HTTP/1.1 server, N workers |

## How to read this file

Every phase has the same shape:

- **Why now** — what breaks or stays unverifiable if this phase is skipped or moved.
- **Depends on** — the phase that must be green first.
- **Tasks** — numbered `N.M`. Each task states **what to build**, the **details that decide
  the shape of the code** (edge cases, error handling, why this way), and **done when** — a
  check that can be run, not an opinion.
- **Public API** — everything that becomes `pub` in this phase. Reviewed before the gate.
- **Gate** — commands that must pass. A red gate blocks the next phase.
- **Size** — expected line count, to notice scope creep early.

Global rules:

- `v test .` passes at every commit (it is recursive) and every example builds; no
  phase leaves the tree red.
- `v fmt -verify .` is part of the gate; no exceptions for "just this file".
- No new dependency without a `SPECIFICATION.md` decision.
- Benchmarks run from phase 2 onwards; a regression over 20% blocks the gate.
- `v doc` builds clean; every `pub fn` and `pub struct` has a doc comment.
- Anything discovered that contradicts `SPECIFICATION.md` is recorded there first, then implemented.

---

## At a glance

| phase | milestone | goal | tasks | gate signal | main risk |
| --- | --- | --- | --- | --- | --- |
| 0 | M1 | scaffold, make the root a module | 4 | `v test .` + example builds | module layout |
| 1 | M1 | core types (Ctx, Response, Body, Error, Middleware) | 11 | `sizeof(Ctx) <= 384` | R2 reuse contract |
| 2 | M2 | router, typed route names | 7 | 1000 routes ≈ 10 routes | R6 |
| 3 | M2 | groups, pipelines, controllers, middleware order | 4 | 3 middleware layers ≈ 9 ns | chain composed twice |
| 4 | M3 | App, options, Server, test client, limits | 10 | `v test .` + 10k requests, no leak | G1 shutdown semantics |
| 5 | M3 | fasthttp adapter + GC soak | 9 | e2e benchmark + flat heap | A3 (GC), R2 |
| 6 | M4 | global chain, middleware (static, logger, cors, ...) | 13 | `v test .` | scope (R4) |
| 6b | M4 | request body: stream-ready source, `io.Writer`, multipart, JSON | 7 | `v test .` + `body_str` cost recorded | body path on the hot path |
| 7 | M4 | examples, docs, benchmarks, CI | 4 | every example `-prod` builds | — |
| 7b | M4 | hot-path allocations: method, header lookup, pre-seeded slices | 3 | 0 B/op on the no-middleware row | another copy on the path |
| 7c | M4 | downstream ergonomics: forms, group root, file MIME, cookie jar | 9 | `v test .` + form benchmark | a second body reader |
| 8 | M5 | ownership transfer: `Conn`, takeover/detach, spawn runtime | 5 | `Ctx` 392 B, 200-connection soak | hot-path branch |
| 9 | M5 | `vix/hub`: own epoll + kqueue reactor | 5 | 10k idle conns, bounded RSS on both OS | loop correctness |
| 10 | M5 | WS and SSE on the hub, custom protocols | 3 | WS conformance, SSE heartbeat | protocol scope |
| 11 | Release | release 0.1.0 | 3 | API review, tag | — |
| 12 | M6 | adapter kit: serializer, arena, worker buffers in `adapter/kit` | 2 | e2e within 2% | a refactor that moves a byte |
| 13 | M6 | own HTTP/1.1 transport: parser, N workers, keep-alive, takeover | 5 | ≤ 0.25 µs/req, both transports compared | the parser |

Total: roughly 4.4k lines of code and 3.6k lines of tests. No phase rewrites another: each
one only adds files, except phase 3 (group API) and phase 5 (adapter registration). M5 runs
before the release and adds roughly 2.2k lines of code and 1.7k of tests; it is the only
milestone that brings a runtime of its own. M6 follows the release with roughly 1.4k lines of
code and 1.1k of tests.

## Milestone M1 — Foundations (phases 0–1)

### Phase 0 — Scaffold

**Why now.** The repository cannot be built (`main.v` and `t3.v` both define `main`), and the
root is not yet a V module. Sources live at the **repository root**: `v.mod name: 'vix'` and
`module vix` in root files make the root the module, and subdirectories are submodules
(`adapter/fast/` → `module fast`, imported as `vix.adapter.fast`). The import path is pinned by
`vix/alias.v`, which aliases `vix` to `@VMODROOT`, so the checkout directory name does not
matter (D75).

**Depends on:** nothing.

**Tasks**

- [x] **0.1 Make the root a library module**

  - Move `main.v` to `examples/hello/main.v` (`module main`). A directory cannot hold two
    modules, and the root becomes `module vix`.
  - `.gitignore` is left alone: `/main` and `/vix` stay as binary guards. The repository
    produces no such binaries, so the patterns are harmless; they are not a path for sources.

  **Done when:**
  ```
  v test .                              # no tests yet, but the module resolves
  v -o bin/hello build examples/hello   # builds and runs
  ```

- [x] **0.2 `v.mod`**

  `name: 'vix'`, `version: '0.0.0'` (the release bump is task 11.3), `license: 'Apache-2.0'`,
  `description` filled in. Keep `dependencies: []` — the core has none. No `min_v_version`:
  V 0.5.3 has no such manifest field (`vlib/v/vmod/parser.v`), it would land in `unknown` and
  never be checked.

  **Done when:** the manifest parses — `v -o bin/hello build examples/hello` succeeds. There
  is no tool that validates `v.mod`: `v doctor` ignores it entirely, even when it is broken.

- [x] **0.3 Repo furniture**

  `README.md` (pitch, links to `SPECIFICATION.md`, `ROADMAP.md`, `CONTRIBUTING.md`), and a
  `CHANGELOG.md` placeholder (header only; entries are written at release time, task 11.2).
  `LICENSE`, `CONTRIBUTING.md` and `AGENTS.md` already exist; they document the exact gate
  below, keep all three in sync.

- [x] **0.4 CI**

  `.github/workflows/ci.yml`, matrix `ubuntu-latest` + `macos-latest`, V pinned to 0.5.3.
  Steps: `v fmt -verify .`, `v vet -W .`, `v test .`, `v check-md .`,
  `v -o bin/hello build examples/hello`.
  No `-prod` yet — it doubles CI time and phases 1–5 do not need it.

  Note: `v test .` is **recursive** and already covers submodules; `v test ./...` is not a
  valid V invocation. `v build .` fails on a library root by design (`project must include a
  main module`), so the gate builds an example instead.

  **Done when:** the workflow is green on the first push of the scaffold.

**Gate**

```
v fmt -verify . && v vet -W . && v test . && v check-md . && v -o bin/hello build examples/hello
```

**Size:** ~50 lines of code, mostly configuration.

---

### Phase 1 — Core types

**Why now.** Everything else is built on these types: the router returns handlers that take
`Ctx`, middleware wraps `Handler`, the adapter fills `Ctx` and serializes `Response`. If the
shape of `Ctx` is wrong, every later phase inherits the mistake. This phase is also where the
performance budget is set: `Ctx` allocation, response construction and middleware composition are
decided here and cannot be fixed later without breaking the API.

**Depends on:** phase 0.

**Files:** `kv.v`, `ctx.v`, `state.v`, `response.v`, `error.v`,
`chain.v` plus `_test.v` for each.

- [x] **1.1 `kv.v` — the three value types**
  `HeaderKV{key, value}`, `ParamKV{key, value}`, `StateKV{key, typ string, value voidptr}`.

  Why slices and not maps: a map field in `Response` costs 33 ns per response and a slice
  costs 0 (E44). The same reasoning applies to params and headers — maps also allocate on
  every insert, which is exactly what `-prealloc` cannot tolerate (E19).

  `StateKV` carries `typ` because the type parameter at the call site is not linked to the
  string key: without the tag, `get[Post]('user')` on a value stored as `User` reads a foreign
  struct silently (E70). This is not optional.

  **Done when:** `sizeof` of each type is asserted in a test (`HeaderKV` = 2 strings,
  `StateKV` = 2 strings + pointer) so an accidental field addition is caught.

- [x] **1.2 `ctx.v` — the `Ctx` struct**
  Target: `sizeof(Ctx) <= 256` (E46: 224 B costs 59 ns to allocate, 2808 B costs 318 ns);
  raised to **384** after the response moved into the context (D92, E120).

  ```v
  pub struct RawRequest {
  pub mut:
  	method []u8     // borrowed from the adapter, one pointer in Ctx (D58)
  	path   []u8
  	query  []u8
  	body   []u8
  }

  pub struct Ctx {
  pub mut:
  	params  []ParamKV       // copied strings, filled by the router
  	headers []HeaderKV      // lazily materialized on first header() call
  	state   []StateKV       // lazily allocated, cleared by reset()
  	app_raw voidptr         // the user's App, see 1.6
  mut:
  	raw           &RawRequest = unsafe { nil } // borrowed request data, private (D47, D58)
  	cached_path   string      // one copy per request, not per call (D51)
  	cached_body   string
  	path_ready    bool
  	body_ready    bool
  	headers_ready bool
  	expired       bool        // guards raw_* after the request (D56)
  }
  ```

  Budget: a slice is 48 B on V 0.5.3, so the four raw slices cannot sit in `Ctx` directly
  (E80: that is 400 B). They live behind one `&RawRequest` pointer: 3 collection slices
  (144 B) + 2 cached strings (48 B) + `voidptr` (8 B) + pointer (8 B) + 4 flags ≈ 216 B,
  under the phase-1 limit of 256 B; D92 later raises the limit to 384 B and the measured size
  to 376 B. `query_string()` is not cached — it is read rarely and copying it
  per call is cheaper than 24 B of struct on every request.

  Rules that must not be broken:

  - **No `http.Request` inside** (E46: 2808 B, 318 ns per request).
  - **Borrowed data is private** (D47). A `[]u8` that outlives the request is a use-after-free
    that V cannot express; the only safe surface is a copying accessor.
  - **`RawRequest` is adapter-owned and reused** across requests on the same connection or
    worker; `Ctx` only points at it (D58).
  - The two `cached_*` strings exist so an accessor copies once, not per call (D51).

  **Done when:** a test asserts `sizeof(Ctx) <= 384`, and `v -prod test .` still passes
  after the struct grows — the budget is a test, not a comment.

- [x] **1.3 Accessors**
  `param(name) string`, `param_i64(name) !i64`, `param_int(name) !int`, `query(name) string`,
  `query_int(name) !int`, `header(name) string`, `cookie(name) string`, `body_str() string`,
  `path() string`, `query_string() string`.

  Details:

  - **Strict parsing only.** `strconv.parse_int` / `parse_i64`, never `string.int()` — it is
    silently lossy (`'12abc'.int() == 12`, overflow clamps, E11). A bad value returns an
    error, the handler decides whether that is a 400.
  - **Percent-decoding is lazy and per-value**, never at match time (D10, E20). The router
    matches the raw encoded path; `param()` decodes when called.
  - `header()` is case-insensitive on lookup, but the adapter must not build a header map
    (E43: the stdlib allocates a cookies map and validates every header per request). Headers
    are materialized into `[]HeaderKV` on the first `header()` call and reused afterwards.

  **Done when:** table tests cover `%2F` in a param, a missing param, `'12abc'` (must be an
  error, not 12), a repeated header (first value wins, documented), and a header looked up in
  different cases.

- [x] **1.4 Copy-on-access and the raw escape hatch**
  `path()`, `query_string()`, `body_str()` return `raw_*.bytestr()` cached in `cached_*`
  (E74: `bytestr()` copies; `buf.str()` returns `[104, 101, ...]`, which is not the text).

  `raw_body() []u8` and `raw_header(name) []u8` return the borrowed slice, documented as
  "valid only inside this handler" and guarded by `expired`: after the request ends, the
  accessor panics with a clear message (D56, E75).

  Honest limitation to write in the doc comment: the guard catches a retained `&Ctx`, **not** a
  retained `[]u8`. A handler that stores the slice and reads it later gets silently changed
  bytes; that is the price of the escape hatch and the reason it is not the default.

  Cost of the default path: 15 ns for a 25–120 B value, 85 ns for a 1 KB body (E77).

  **Done when:** a test proves that a handler which never touches the body performs zero body
  copies (counter or allocation measurement), and that `raw_body()` after the request panics.

- [x] **1.5 `reset()`**
  Clears `params`, `state`, `headers`, all `cached_*`, `expired`; keeps the backing arrays so
  the next request reuses capacity (E32: per-request allocation leaks under `-prealloc`).
  `app_raw` is **not** cleared — it is per-process, not per-request.

  `reset()` is part of the public API because the adapter calls it and tests must be able to
  call it too (D18).

  **Done when:** a test calls `reset()` 100k times in a loop and asserts the process RSS does
  not grow (the only reliable way to prove "no reallocation").

- [x] **1.6 `state.v` — request state and dependencies**

  ```v
  pub fn (mut c Ctx) set[T](key string, v &T)
  pub fn (c &Ctx) get[T](key string) !&T
  pub fn (c &Ctx) get_opt[T](key string) ?&T
  pub fn (c &Ctx) app[T]() &T
  ```

  - `set` stores `typeof[T].name` in `StateKV.typ`; `get` compares it and returns
    an error like "state key `x` holds User, requested Post" on mismatch (D53, E70).
  - `get` returns `!&T` and not `?&T`: an Option cannot be propagated with `!` inside a handler
    that returns `!Response` (E59).
  - `app[T]()` is a plain cast of `app_raw` — 0 ns (E33). No map lookup, no string key.
  - Key convention: module-level `const key_user = 'users.user'` — namespaced to avoid
    collisions between third-party middleware.
  - `&T{}` already heap-allocates, so no `@[heap]` is needed on stored types (E76). `@[heap]`
    is required only for controllers (phase 3).

  **Done when:** tests cover set/get, missing key, wrong type (clear error, not garbage),
  `get_opt` returning none, and `app[T]()` returning the same pointer that was passed to
  `vix.new` (phase 4).

- [x] **1.7 `response.v` — `Response` and `Body`**

  ```v
  pub type Body = Text | File | Stream

  pub struct Response {
  pub mut:
  	status  int = 200
  	body    Body
  	headers []HeaderKV
  }
  ```

  - 88 bytes with a slice field; a map field would cost 33 ns per response (E44). `Body` as a
    sumtype is 32 B (E83) — the original 64 B target was arithmetically impossible.
  - `Text{value string}`, `File{path string}`, `Stream` — no variant carries a content type
    (D63). The `Stream` variant carries no producer yet; the adapter designs it in phase 5.
  - Builders: `vix.json(x)`, `vix.text(s)`, `vix.html(s)`, `vix.redirect(url)`,
    `vix.no_content()`, `vix.file(path)` — every one returns 200 and `.status(code)` changes
    it. `vix.stream(...)` lands with the adapter, where it gets a consumer.
  - Chainable on the value: `.header(k, v)`, `.cookie(name, value, opts CookieOpts)`,
    `.status(code)` (D13); each returns a modified copy (D52).
  - Method sugar on `Ctx` that just returns a `Response`: `ctx.json(x)`, `ctx.text(s)`,
    `ctx.html(s)`, `ctx.redirect(url)` (D31, D34). These are convenience, not a second API.

  **Done when:** JSON encoding goes through `json2` (E14: the `json` module no longer exists),
  `sizeof(Response)` is pinned by a test (88 B, E83), and the headers are a slice, not a map.

- [x] **1.8 `error.v` — errors**

  ```v
  pub enum Env { dev, prod }

  pub struct HttpError implements IError {
  	status  int
  	code    string
  	kind    string
  	message string
  }

  pub fn (e HttpError) msg() string { return e.message }
  pub fn (e HttpError) code() int { return e.status }

  @[params]
  pub struct FailOpts { status int = 500, code string, message string }
  pub fn fail(opts FailOpts) HttpError
  ```

  - A struct cannot be named `Error` at all (`cannot register struct 'Error'`, E61), and
    `builtin.Error` cannot be qualified — hence `HttpError`. It does **not** embed `Error`: it
    declares `implements IError`, which the compiler checks at the declaration (E87).
  - The field must not be named `msg`: it collides with the `msg()` method (E58). The field
    `code` coexists with `code() int`, which returns the status (E86).
  - `render(err IError, opts RenderOpts) Response` with `@[params] RenderOpts{ accept, env }` —
    `application/problem+json` for APIs, an HTML page for browsers, plain text otherwise (D14,
    D66).
  - `fail` takes `@[params] FailOpts`, so a status, a code and a message are named at the call
    site and cannot be swapped by position (E63). An omitted status is a 500.
  - Dev mode shows the message; prod shows only `code` (an unknown error becomes
    `500 internal`).
  - Anything that is not an `HttpError` becomes a 500 and is logged with its message; a stack
    trace needs the panic-recovery path (D66).

  **Done when:** tests cover `fail(404, ...)` rendering as JSON/HTML/text, an arbitrary error
  becoming 500, and prod mode hiding the message.

- [x] **1.9 `chain.v` — `Handler`, `Middleware`, `before`, `compose`**

  ```v
  pub type Handler = fn (mut c Ctx) !Response
  pub type Middleware = fn (Handler) Handler

  pub fn before(f fn (mut c Ctx) !) Middleware
  pub fn compose(chain []Middleware, h Handler) Handler
  ```

  - `compose` is the **only** place that builds a chain, and it is called at registration
    only. Composing per request costs 780 ns vs 12.9 ns for a pre-composed chain — 60x (E64).
  - `before` is one layer; `after` is deliberately absent (D57: it cannot see handler errors,
    and a middleware that swallows them breaks outer middleware such as transactions).
  - Post-processing is an ordinary `Middleware`; it sees the error via `or` and can rewrite it.

  **Done when:** a test shows `compose` is called once for N requests (call counter), a middleware
  can short-circuit without calling `next`, and a middleware sees the handler error while a `before`
  hook does not.

- [x] **1.10 Tests and benchmarks**
  `ctx_test.v`, `state_test.v`, `response_test.v`, `error_test.v`,
  `chain_test.v`; `benchmarks/ctx.v` measuring allocation per request, `reset()` cost
  and accessor cost.

- [x] **1.11 `HeaderName` — named headers**

  ```v
  pub enum HeaderName { accept, authorization, cache_control, ... }
  pub fn (h HeaderName) str() string
  ```

  - `Ctx.header(HeaderName)` and `Response.header(HeaderName, value)` for the known names;
    `header_custom(string)` for the rest, and `raw_header` stays string-only (D67).
  - `str()` is the canonical spelling, so the enum form fixes the casing a hand-written
    string gets wrong (`.etag` → `ETag`).
  - Every `Response` builder stays infallible: name and value validation belongs to the
    adapter's serializer, the one place where a `\r\n` becomes response splitting (D67).
  - `net.http.CommonHeader` is not reused — importing `net.http` costs 0.65 s per build
    (E67).

  **Done when:** a test pins the canonical spelling of every value, and `header(.x)` is
  proven equal to `header_custom('X')`.

**Public API:** `Ctx`, `Request`, `Response`, `Method`, `Reply`, `Body`, `Text`, `File`, `Stream`,
`CookieOpts`,
`SameSite`, `HttpError`, `Env`, `FailOpts`, `HeaderName`, `Handler`, `Middleware`, `before`,
`compose`, `json`, `text`, `html`, `redirect`, `no_content`, `file`, `fail`.

**Gate**

```
v test . && v -prod test .
v -prod run benchmarks/ctx.v
```

**Risks:** R2 (`reset()` must be provably complete), R3 (`voidptr`), A2 (borrowed data).

**Size:** ~800 lines + ~500 lines of tests.

---

## Milestone M2 — Routing (phases 2–3)

### Phase 2 — Router

**Why now.** The router is what turns a `Ctx` into a handler call, and it defines the URL
contract users cannot change later (param syntax, trailing slash, priority, 405 behaviour).
It is also the phase where named routes appear, because retrofitting names onto an existing
route table is an API break.

**Depends on:** phase 1.

**Files:** `tree.v`, `router.v`, `route.v`, `tools/gen_routes.v` (late),
`router_bench_test.v`.

- [x] **2.1 `tree.v` — segment trie**
  Node: static children, one param child, one wildcard child, one handler index per method.

  - Children are stored in a `map[string]int` for now. The flat-edge-list variant saves memory
    at 10k+ routes but is 7x slower at a 1000-way fanout without a hybrid (E72), so it is
    deferred (D50) — but access goes through `fn (t &Trie) child(idx int, seg []u8) int` so the
    switch touches one function.
  - One param child per node is enough: two different param names in the same position is a
    registration error (`/users/{id}` and `/users/{name}` conflict).

  **Done when:** nodes can be inserted and looked up, and `child()` is the only access path.

- [x] **2.2 Matching**
  `match(method Method, path []u8) MatchResult` where `MatchResult` is either a handler index,
  `not_found`, or `method_not_allowed{allowed []string}`. `Method` is resolved once by the
  caller, so the matcher has no fallible method parsing in its loop. It is public: it is what
  `Ctx.method()` returns, and `str()` gives the wire spelling.

  - Iterate segments by index over `[]u8`; never `split('/')` — it allocates per request.
  - Priority is **static > param > wildcard**, independent of registration order (D10).
  - Backtracking: if the static branch fails, the param branch must still be tried
    (`/users/me` registered as static must win, but `/users/{id}` must still match `/users/42`).
    This is the one place where a naive trie gets it wrong; the test table must include a
    static route that shadows a param route and a path that only the param route can match.
  - 405 collects the allowed methods while matching, and the response carries `Allow` (D10).
  - Trailing slash is strict: `/x` ≠ `/x/` (D10). A redirect middleware is opt-in, not default.
  - Case-sensitive. Wildcard `{*path}` matches the rest including slashes and may be empty.

  **Done when:** the table test covers priority, backtracking, 405 + `Allow`, `%2F` inside a
  segment, empty wildcard, double slashes, and a 1-segment vs 4-segment path.

- [x] **2.3 `router.v` — registration API**

  ```v
  fn (mut r Router) get[T](target T, h Handler, opts RouteOpts) !void
  fn (mut r Router) post[T](...), put[T], patch[T], delete[T], head[T], options[T]
  fn (mut r Router) handle[T](method string, target T, h Handler, opts RouteOpts) !void
  ```

  - `get` is generic over the target so one function accepts both a path string and an enum
    member (D36, E51: `$if T is string { } $else { }` inside a generic method).
  - `RouteOpts` is `@[params]` so call sites read `r.get('/x', h, name: 'x', middleware: [...])`;
    `handle` is generic over the target like the verbs, so a table-driven registration takes an
    enum member too
    (E63: named arguments require `@[params]`).
  - Registration returns an error, not a panic: duplicate path+method, empty segment, a param
    name repeated in one pattern, and a path that does not start with `/` are all startup
    errors.

  **Done when:** `r.get('/health', h)` and `r.get(Route.user, h)` both register a working
  route, and every invalid registration returns an error in a table test.

- [x] **2.4 `route.v` — typed names**

  ```v
  @[attribute]
  pub struct Path { value string }

  pub enum Route {
  	@[vix.Path('/users/{id}')]
  	user
  	@[vix.Path('/users')]
  	users
  }
  ```

  - `$for e in T.values` yields `EnumData{name, value, attrs, attributes}` — use `e.name`,
    not `e.str()` (E48). Enum values carry typed attributes (E49).
  - Paths inside enums are **relative to the mount point**; an absolute path doubles under a
    group prefix (`/api/v1/api/v1/users`, E57). Registration applies the prefix.
  - Names are keyed by `typeof[T].name + '.' + e.name`, so two modules can both have
    `Route.user` (D40).
  - Enum members may be ordinary words; V keywords need a suffix (`type_`, `in_`) (E50).

  **Done when:** an enum-declared route registers with the same path as the string form, its
  name is namespaced by the enum type, and a member without `@[Path]` is a registration error.
  The mount prefix is applied by the group API and is checked in 3.1.

- [x] **2.5 `path_for`, `route_names`, `check_names`**

  ```v
  pub fn (r &Router) path_for[T](name T, params map[string]string) !string
  pub fn (r &Router) route_names() []string
  pub fn (r &Router) check_names[T]() !void
  ```

  Delivered in two steps: the router primitive first, then the application and context forms —
  `App.path_for`, `App.url_for` (absolute, behind `Options.base_url`) and the same two on
  `Ctx`, so a plain handler links without capturing the app (D95/D96).

  - `path_for` must use a **prebuilt map**, not a comptime enum scan: the scan is O(n) per call
    (32 ns at 10 members, 490 ns at 1000, 12.7 µs at 5000 — E55).
  - `path_for` returns an absolute path and fills `{id}`/`{*rest}` from the map; a missing
    parameter is an error, not an empty string.
  - `check_names[T]()` is called once at startup and fails if an enum member has no
    corresponding route — this is what makes "renamed the route, forgot the enum" a startup
    error instead of a 404 in production.

  **Done when:** tests cover a path with one param, a wildcard, a missing param (error), and
  `check_names` failing for an enum member that was never registered.

- [~] **2.6 `tools/gen_routes.v` — only for large apps** — deferred indefinitely.
  For an app with ≥ ~1000 routes, hand-writing an enum costs two lines per route plus an O(n)
  comptime scan at startup (E54: 20 000 registrations in 0.17 s — fine; E55: the scan is the
  problem, not the enum). The generator reads the route files, emits `enum Route` with
  `@[Path]` attributes, and a CI test fails when the generated file is stale.

  This is opt-in: the small-app path (hand-written enum, D38) must never depend on it.

  **Done when:** running the generator on `examples/api` reproduces the checked-in file byte
  for byte.

- [x] **2.7 Benchmark**
  `router_bench_test.v` (root module, gated by `VIX_BENCH`): 10 / 100 / 1 000 / 10 000 routes,
  hit and miss on a fixed 4-segment path, matching only (no handler), reporting ns/op and node
  count.

  It cannot live in `benchmarks/`: that directory is `module main` while `Trie`, `Router.trie`
  and `match` are private, so a benchmark there can only measure a public dispatch entry
  point, and that arrives with the adapter. A root-module file measures the matcher without
  widening the public API; `query_bench_test.v` and `error_bench_test.v` already work that way.

  Reference numbers to stay within 20%: hit 55–59 ns, miss 16–18 ns, flat from 10 to 10 000
  routes (E93). The rejected shape that converts the path with `bytes()` per iteration is
  reported next to them (61–68 ns), so the copy stays visible instead of creeping back in.

  **Done when:** `env VIX_BENCH=1 v -prod -stats test router_bench_test.v` prints one row per
  size and every row stays within 20% of E93.

**Public API:** `Router`, `Group` (phase 3), `Path`, `path_for`, `url_for`, `check_names`,
`route_names`, `RouteEntry`, `RouteOpts`, `Options.base_url`.

**Gate**

```
v test .
env VIX_BENCH=1 v -prod -stats test router_bench_test.v
```

**Risks:** R6 (value-registered routes carry no metadata — accepted).

**Size:** ~700 lines + ~600 lines of tests.

---

### Phase 3 — Groups, pipelines, controllers

**Why now.** This is where the four middleware levels (D26) and the controller style (D27) become
real. It must come after the router because groups are prefix + middleware accumulation over the
same registration path, and before the adapter because middleware order is testable without a
socket.

**Depends on:** phase 2.

**Files:** `group.v`, `pipeline.v`, `group_test.v`, `benchmarks/middleware.v`.

- [x] **3.1 `group.v`**

  ```v
  pub struct Group {
  mut:
  	router   &Router
  	prefix   string
  	middleware    []Middleware
  	pipes    []string
  }
  ```

  - `g.group('/v1', fn [users] (mut g Group) ! { ... })!` nests to arbitrary depth. The closure
    returns an error, so a bad registration inside a group is reported by the caller. Closures must
    list captures explicitly (`fn [users]`, E56) — document this in the README, it is the most
    common first error.
  - `g.use(middleware)` adds a group middleware; `g.pipe('api')` attaches a named pipeline.
  - `g.get/post/...` mirror the router and accept the same generic target.

  **Done when:** three-level nesting produces `/a/b/c/x`, the middleware order in 3.2 holds, and an
  enum route mounted under `/api/v1` produces `/api/v1/users`, not `/api/v1/api/v1/users`.

  A string target inside a group is relative to the mount point too, and it must still start
  with `/`: `/api` + `/users` is `/api/users`, while `users` is a registration error. A captured
  pointer is listed in the closure without `mut` — a `mut` capture holds the address of the
  variable, which dies with the closure that created the middleware (E94).

- [x] **3.2 Chain assembly**
  Order is fixed: **global → pipelines → groups (outer→inner) → route → handler**.
  The chain is composed **once**, at registration, and the resulting `Handler` is stored in
  `RouteEntry` (D43, E64).

  - An unknown pipeline name is a startup error.
  - `compose` is called from exactly one place; a test asserts the composition count does not
    grow with request count.

  **Done when:** the order test prints the expected sequence for 3 nested groups + 2 pipelines
  + 1 route middleware, and the composition counter stays at 1 after 1 000 requests.

  The pipeline registry and the single assembly function live in `pipeline.v`; global
  registration is `App.use` in `app.v`. The order test attaches one pipeline, because the order
  is defined per name and a second name would only repeat it.

- [x] **3.3 Controllers**

  ```v
  @[heap]
  pub struct Users {
  mut:
  	db &Database
  }

  pub fn (u &Users) show(mut c Ctx) !Response { ... }

  // routes file
  users := &Users{db: app.db}
  r.get(Route.user, users.show)!
  ```

  - `@[heap]` is required **exactly here**: a bound `&self` method value cannot escape a
    function otherwise (`error: method 'Users.show' cannot be used as a variable outside
    'unsafe' blocks`, E5/E76). It is a type-level annotation with zero runtime cost.
  - Alternative without the attribute:
    ```v
    r.get('/users', fn [users] (mut c Ctx) !Response { return users.show(mut c) })
    ```
    A normal call inside a closure, verified to compile. Document it as a workaround, not as
    the recommended style.
  - No auto-registration, no attributes on methods, no base class (D27).

  **Done when:** a controller with mutable state is registered, two requests see the state
  change, and the no-`@[heap]` workaround is covered by a test too.

- [x] **3.4 Short-circuit and unwinding**
  A middleware that does not call `next` short-circuits the rest of the chain. An around
  middleware sees the error returned by inner middleware and can rewrite it.

  **Done when:** tests cover: a `before` middleware returning 401 stops the handler; an around
  middleware observing a 500 from the handler; a middleware that rewrites the status of a stream
  response before it starts.

**Public API:** `Group`, `Router.pipeline`, `Router.group`, `App.use`, `RouteOpts`.

**Gate**

```
v test . && v -prod test .
v -prod run benchmarks/middleware.v    # 3 middleware layers ≈ 9 ns (E95)
```

**Size:** ~300 lines + ~400 lines of tests.

---

## Milestone M3 — Serving (phases 4–5)

### Phase 4 — App, options, server interface, test client

**Why now.** Everything above is a library; this phase makes it an application. The `Server`
interface must exist before the adapter so the adapter has a contract to implement, and the
test client needs an `App` to drive.

The client (4.4–4.6) comes **before** the limits (4.7), because every task after it is
verified with a request, not with a hand-built `RawRequest` and a fake adapter. A limit test
that has to assemble a fake transport checks the transport, not the limit.

**Depends on:** phase 3.

**Files:** `app.v`, `options.v`, `server.v`, `test/{client,response}.v`, `limits.v`, tests.

- [x] **4.1 `app.v`**

  ```v
  pub fn new[A](app &A) &App
  pub fn (mut a App) routes(f fn (mut r Router) !) !
  pub fn (mut a App) listen(addr string) &App
  pub fn (mut a App) configure(opts Options) &App
  pub fn (mut a App) run(server Server) !
  ```

  `listen` and `run` need the `Server` interface and `Options`, so they land with 4.3, which
  also carries the fake adapter and the request-serving half of this task's *Done when*. This
  task delivers `App`, `new`, `routes` and the private dispatcher that maps a `RawRequest` into
  a `Ctx`, matches it and renders the result; its test drives that dispatcher directly.

  - `routes` takes a closure that returns an error, the same shape as `Router.group` and
    `Group.group`: a `!` inside a void closure is a panic, so a duplicate route would crash the
    boot instead of reporting itself. The call site is `app.routes(routes)!` in a `!`-returning
    `main`, or `or { panic(err) }` otherwise.
  - `new[A]` stores the user's app in `App.user_state_ptr` **and** anchors it with a closure
    (`keepalive: fn [a] [A] () {}`) so the GC cannot collect it (D49, E71). The generic list
    `[A]` on the anonymous function is required inside a generic function (E2).
  - `ctx.app[T]()` returns that pointer (phase 1).
  - `App` holds the router and the anchor. `Options` (4.2) joins it with its own task, the
    server instance only with graceful shutdown (4.8), and the error handler and the status
    hooks with 4.9.
  - Path values are not the matcher's job. `RouteEntry` keeps the parsed pattern and the
    dispatcher calls `extract_params` on a hit, so a static route pays nothing for values it
    cannot have and the matcher keeps its E93 numbers (E98). The price of the copy is measured
    in `extract_bench_test.v`, a separate binary: adding rows to `router_bench_test.v` shifts
    its existing ones by ~10 ns.
  - `HeaderName` gains `allow`, which the 405 response needs (D10).

  **Done when:** `vix.new(&App{db: db})`, one route, and a request reaches it in process (the
  fake adapter that does the same through `App.run()` arrives with 4.3).

- [x] **4.2 `options.v`**
  `Options{addr, env, workers, reuse_ctx, shutdown_timeout, limits}` with env overrides
  `VIX_ADDR`, `VIX_ENV`, `VIX_WORKERS`, `VIX_REUSE_CTX`, `VIX_SHUTDOWN_TIMEOUT`. Code values
  win over env (D19). No config file, no TLS variables (D54).

  The struct is `@[params]`, so a caller names only the fields it changes. `limits` needs
  the `Limits` type and joins the struct with 4.7. `env` and `reuse_ctx` are
  `?Env` and `?bool` so that an explicit `.dev` or `false` is a decision, not "unset"; the
  other three keep the plain zero as "unset" (D71, E99).

  **Done when:** a test sets the env vars and asserts they are picked up only when the code
  did not specify a value.

- [x] **4.3 `server.v`**

  ```v
  pub interface Server {
  mut:
  	run(app &App, opts Options) !
  	shutdown() !
  }

  pub fn (mut a App) listen(addr string) &App
  pub fn (mut a App) configure(opts Options) &App
  pub fn (mut a App) run(server Server) !
  ```

  One adapter is enough for v0.1, and it is a **value passed to `run`**, not an entry in a
  registry: a module-level registry needs `__global` and `-enable-globals` (E100), and the
  caller already holds the adapter it configured. `nethttp` in v0.2 is then one more
  constructor. `configure` merges the fields the caller set, so `listen(addr)` is its sugar
  for the address and the two can be called in either order; `run` resolves the environment
  last (D72, D73).

  The fake adapter is the test adapter and lives in `server_test.v`, not in its own file: V
  compiles every `_test.v` separately, so a helper cannot be shared between test files, and a
  non-test `fake_adapter.v` would ship test code in the library. It closes the
  request-serving half of 4.1.

  **Done when:** the fake adapter is passed to `App.run()`, the request reaches the handler,
  and the adapter sees the resolved `Options`.

- [x] **4.4 `test/client.v` — the in-process client**

  ```v
  pub fn test.new(app &vix.App) &Client
  pub fn (mut c Client) get(target string) &TestResponse
  pub fn (mut c Client) post(target string) &TestResponse
  pub fn (mut c Client) put/patch/delete/head/options(target string) &TestResponse
  pub fn (mut c Client) header(name string, value string) &Client
  pub fn (mut c Client) body(data []u8) &Client
  pub fn (mut c Client) json[T](body T) &Client
  pub fn (mut c Client) form(fields map[string]string) &Client
  pub fn (mut c Client) cookie(name string, value string) &Client
  ```

  In process a request costs 0.37 µs against 113 µs over loopback (E18), which is why the
  client, not a socket, is the primary test layer. The client lives in `test/` (`module test`,
  imported as `vix.test`) and goes through the public `App.serve_into`, so it reaches no
  private symbol and a test exercises the same dispatch an adapter does. It builds what an
  adapter builds: the target is split at the first `?` into the raw path and the bare query
  (D59), headers are a raw `Name: value\r\n` block, cookies share one `Cookie` line. The
  client is chainable and drops its per-request state after every response.

  `App.serve_into(mut c Ctx, raw &RawRequest)` exists for this task **and** for the adapter:
  it resets the context, points it at the request and marks it expired when the response is
  built, which is exactly the `reuse_ctx` path (D18, D56). `App.serve(raw)` is its one-shot
  wrapper and what a transport adapter calls.

  **Done when:** a request reaches a handler through the client, and a query, a JSON body, a
  form body, a header and a cookie all arrive intact.

- [x] **4.5 Assertions**
  `status() int`, `text() string`, `json[T]() !T`, `header(name string) string` (first value,
  case-insensitive), `has_header(name string) bool`, `body() []u8`, and `raw() vix.Response` for
  the case that needs the body variant itself. A file or a stream has no in-memory body, so
  `text()` and `body()` return an empty value; a test that needs a file's bytes asserts on the
  file, not on the response.

  **Done when:** a typed body round-trips, and a miss and a wrong method are asserted through
  the client.

- [x] **4.6 Reuse proof**
  The client keeps one `Ctx` and serves every request through `serve_into`, so `Ctx.reset()`
  runs on every request of every handler test. The test runs a warmup, then **two equal
  batches** and asserts the **live** heap (`gc_memory_use()`) is flat in the second: a leak
  grows both batches, the collector settling shows up only in the first. `gc_heap_usage()
  .total_bytes` is cumulative and cannot express "no growth" (E101). The measurement skips
  when the heap is not accounted (`-gc none`, `-prealloc`).

  **Done when:** the second batch of 5 000 requests grows the live heap by less than 256 KB.
  Measured: +667 KB then −465 KB in a dev build, +774 KB then −365 KB under `-prod`, so the
  second batch is flat and 256 KB still catches a leak of 52 bytes per request.

- [x] **4.7 `limits.v` — limits and timeouts**
  All on by default, all configurable, each violation a typed `HttpError` (not a dropped
  socket):

  | limit | status | note |
  | --- | --- | --- |
  | body size | 413 | checked before reading, not after; one limit per application (D82) |
  | header count/size | 431 | |
  | request deadline | 504 | deadline propagated via `Ctx` |
  | concurrent requests | 503 | a semaphore, not a queue |

  This is correctness, not a feature: without a body limit one request can exhaust memory.

  **Done when:** each limit has a test that trips it and asserts the status and the error
  shape.

- [x] **4.8 Graceful shutdown**
  Stop accepting new connections, let in-flight requests finish, close streams, then exit;
  bounded by `shutdown_timeout` (G1). `SIGTERM`/`SIGINT` handled in `run()`.

  **Done when:** a fake adapter test starts a slow handler, triggers shutdown, and asserts the
  handler completes and no new request is accepted.

  Delivered as `App.stop()` plus the atomic flag the dispatcher reads: the signal handlers only
  raise the flag and a watcher goroutine turns it into `stop`, because a signal context cannot
  take a lock (D78). Closing an open stream stays with the adapter (5.3).

- [x] **4.9 Panic recovery and hooks**
  `app.error_handler(fn (c &Ctx, err IError) Response)` and
  `app.on_status(fn (c &Ctx, resp Response) Response)` (D14). A panic before headers is a
  500; a panic inside a started `Stream` closes the connection (G4).

  **Done when:** a panicking handler returns 500 with a logged stack, and a panic during a
  stream closes the connection without corrupting the response.

  The stack is not reachable: `recover()` returns only the message (E107), so the log line
  carries the method and the route pattern instead. The started-stream half is 5.3. Both hooks
  take `mut c Ctx` rather than the `&Ctx` sketched above, so a hook can read request headers
  (D80).

- [-] **4.10 Per-route body limit** — removed, superseded by D82.
  The task added `RouteOpts.max_body_size`, `Group.max_body_size(limit)`,
  `RouteEntry.max_body_size` and `App.check_body_size`. The dispatcher checked the body after
  the match, so the limit protected no memory, and a raised route forced the transport to
  buffer up to the largest route limit for every route. v0.1 keeps one application-wide limit
  (`Limits.max_body_size`), enforced by the dispatcher before the match and by the adapter
  before it reads the body.

**Public API:** `App`, `new`, `Options`, `Server`, `configure`, `serve`, `serve_into`, `stop`,
`error_handler`, `on_status`, `Ctx.render_error`, `vix.test.new`, `Client`, `TestResponse`,
`Limits`, `Limits.check_body_size`, `Limits.check_headers`, `Ctx.remaining`, `Ctx.timed_out`.

**Gate**

```
v test . && v -prod test .
```

**Size:** ~650 lines + ~600 lines of tests.

---

### Phase 5 — fasthttp adapter

**Why now.** Last, because it is the riskiest and slowest part, and because everything else
must be verifiable without a socket. It is also the only phase that can prove or kill the
performance claims.

**Depends on:** phase 4.

**Files:** `adapter/fast/{fast.v,write.v,stream.v}`, tests,
`benchmarks/{e2e.v,soak.v,wire/wire.v}`.

- [x] **5.1 Map the request into `Ctx`**
  From `fasthttp.HttpRequest`: method, raw path, raw query, body, headers — as borrowed slices,
  no copies, no `http.parse_request` (E42: ~2 µs per request).

  - `raw_path` is the raw percent-encoded target (E20).
  - Headers are materialized on the first `header()` call into `[]HeaderKV` (E43).
  - The `Ctx` is filled, not allocated, when `reuse_ctx` is on (D18).

  Delivered as `adapter/fast/{fast.v,write.v}` plus a socket test and
  `map_bench_test.v` (E110). `fast.new()` takes no arguments: the transport is
  configured from the resolved `Options`, not by a second set of settings. The
  address is split at `run`, `Limits` feed fasthttp's head and body bounds, the
  application reaches the plain append handler through `user_data`, and
  `make_state` gives each worker one reused `RawRequest`. A fresh `Ctx` is served
  per request; `reuse_ctx` and the arena are 5.5. `header_count` stays zero and
  the dispatcher counts the block, because fasthttp does not expose the count
  (E110). The writer is a placeholder for 5.2: it writes a `Text` body and
  answers `File`/`Stream` with a 501.

  **Done when:** a socket test asserts that a request with 20 headers performs zero header
  copies when the handler reads none. — met: the handler sees `c.headers.len == 0`, and
  a sibling route proves the same headers arrive (`X-Probe-19` round-trips).

- [x] **5.2 Own serializer**
  Write status line, headers, `Content-Length` and body into the adapter's output buffer.
  Target < 100 ns; the stdlib `write_to` is 220 ns for a one-header response (E41) and
  `net.http.Response` is 4896 B with a 52.6 ns return cost (E40).

  **Done when:** a benchmark shows the serializer under 100 ns and a byte-level test compares
  the output to a hand-written expected response (CRLF, header order, no duplicate
  `Content-Length`).

  Delivered as a single-pass writer in `adapter/fast/write.v` (E112) and
  `write_bench_test.v`, gated by `VIX_BENCH` like the other adapter benchmarks.

- [x] **5.3 `File`, `Stream`, SSE**
  - `Body.File` → sendfile (`file_path` in fasthttp, E23).
  - `Body.Stream` and SSE → `takeover_conn`, write chunks as they are produced, handle client
    disconnect without leaking the goroutine.
  - `HEAD` strips the body but keeps `Content-Length` (G5).
  - A panic inside a started stream closes the connection (G4).

  **Done when:** tests cover a 1 MB file served with the right `Content-Length`, an SSE stream
  that delivers 3 events and then closes, a client disconnect mid-stream, and `HEAD`.

  Delivered as `vix.StreamWriter`/`vix.StreamProducer`/`vix.Stream{produce}` with the
  `stream` and `sse` builders (D84, E113), and as `write_file`/`write_stream` in
  `adapter/fast/write.v` plus `mime.v` (D85). The producer runs on the worker thread, so a
  client that hangs up ends it through a failed `write` and no goroutine is left behind.
  `HEAD` is proven twice: the serializer keeps the length of a file and the chunked framing of
  a stream, and a registered `HEAD` route serves a 1 MB file with no body. Routing a `HEAD`
  request to the `GET` route of the same path is *not* part of this task — the router
  registers `HEAD` explicitly (`r.head`) and G5's auto-routing half is still open.

- [x] **5.4 Request scratch**
  *(the API is revised by D100: one key per middleware, `App.scratch[T](factory: ...)` where the
  factory is optional and defaults to `&T{}`, an automatic `reset()` on the first access of each
  request, and `ctx.scratch[T](key)` replaces the single-factory form. New public symbols:
  `ScratchKey`, `Resettable` and `ScratchOpts`)*
  `App.scratch(fn () voidptr)` records a factory, and a handler reads the slot through
  `ctx.scratch[T]()` — request-scoped scratch with no locks, documented as the only lock-free
  place (D30, D86). This is what makes per-request buffers and caches possible. The slot is
  **leased for one request and returned afterwards**, not a thread-local pointer, so a future
  M:N scheduler cannot hand one task another's state (D65). The lease lives in the dispatcher,
  not in the adapter's `make_state`: that hook is per worker thread by construction, and every
  adapter and the in-process client go through `serve_into`.

  **Done when:** a test asserts two concurrent requests get different slots and that a slot is
  returned to the pool when its request ends, so no request ever sees another's state. — met:
  `scratch_test.v` holds two requests in their handlers until both have a slot, then checks the
  slots differ, that the factory ran twice and that both slots are idle again; a third test
  proves a sequential request re-leases the returned slot instead of creating a new one.

- [x] **5.5 `reuse_ctx`, `-prealloc` and the request arena** *(the `reuse_ctx` knob is removed by
  D93; the arena stays)*
  The adapter opens a per-request `prealloc_scope_*` arena under `$if prealloc` (D64, E84): leave
  it before serializing, clone what the adapter reads after the handler returns, free it after
  the response is written, abandon it on a panic. A default-GC build compiles the same code
  without the arena. `reuse_ctx` defaults to off and is a performance knob, not a correctness
  requirement (E19 was measured without an arena).

  **Done when:** both builds are tested, neither grows RSS over 10k requests, and the adapter's
  prealloc tests carry `// vtest vflags: -prealloc` and are green. The whole suite is never run
  with `-prealloc`: heap measurements are meaningless there (E85).

  Delivered as `handle_request` opening one scope per request, leaving it before the serializer
  (D87): the arena owns the `Ctx`, the params, the headers and the encoded body, an arena-owned
  file path is copied into a per-worker buffer before the reactor opens the file, a takeover
  stream keeps the scope current while its producer runs, and the scope is freed after the
  response is written. `reuse_ctx` reuses one `Ctx` per worker in a default build and is not applied
  under `-prealloc`, where a reused context would keep pointers into a freed scope; the worker
  scratch gained the reusable `Ctx` and `user_data` now points at an `Endpoint` that carries the
  flag. The RSS gate lives in `fast_test.v` for the default build and in `prealloc_linux_test.v`
  for the `-prealloc` build; that file is Linux-only because the transport's kqueue append path
  does not reclaim its output buffer under `-prealloc` (R10), and `fast.run` now refuses the
  combination instead of growing the process without a bound.

- [x] **5.6 Protocol details**
  405 with `Allow`, `OPTIONS` (G6), keep-alive, chunked request bodies, graceful shutdown
  wired to the adapter.

  **Done when:** socket tests cover each of them.

  Delivered as an automatic `OPTIONS` in the dispatcher (D88) and an in-place dechunk in
  `map_request` (D89), plus socket tests for the 405 with `Allow`, `OPTIONS`, a pipelined
  keep-alive pair, a chunked body with an extension and a trailer, and a shutdown that lets the
  running request finish and closes the listener. The chunked case is covered under `-prealloc`
  too, because the arena is what makes a decode buffer unsafe. The shutdown was already wired:
  `App.stop` tells the adapter and `handle.shutdown(timeout)` drains the in-flight requests;
  what was missing was the proof over a socket.

- [x] **5.7 Socket tests**
  `adapter/fast/fast_test.v`: keep-alive, chunked body, 405, HEAD, range request, SSE,
  client disconnect, 10k-request soak.

  Delivered across 5.1–5.6, each item a socket test in `fast_test.v` (or `prealloc_linux_test.v`
  under `-prealloc`): keep-alive with pipelined requests, a chunked body with an extension
  and a trailer, a 405 with `Allow`, `HEAD` on a 1 MB file, SSE, a client disconnect that
  stops the producer, and 10 000 requests through one connection with a bounded RSS. The
  `Range` item is a real partial response (D90): a `File` answers a single satisfiable range
  with `206` and `Content-Range`, an unsatisfiable one with `416`, and a multi-range or
  malformed header with the whole file. The writer takes every header spelling from
  `HeaderName` and reads the request header through `vix.request_header`, so the adapter
  keeps no second parser (D91).

- [x] **5.8 GC soak and e2e benchmark**
  `benchmarks/soak.v`: 60 s at fixed RPS, sampling `gc_heap_usage()` every 1 000 requests,
  recording a latency histogram. Gate: `heap_size` flat after warmup, p99 stable,
  `bytes_since_gc` not growing. Run twice — default GC and `-prealloc` (D48, E73).

  `benchmarks/e2e.v`: hello world, JSON, 5 middleware, 1 param. Record the numbers in
  `SPECIFICATION.md` as new `E*` entries.

  Delivered as two `module main` programs plus `benchmarks/wire/`, a keep-alive client that
  reuses its request, read and response buffers, so neither program measures its own
  allocator. The soak paces on an absolute schedule (sleep for the bulk of the gap, spin for
  the last 100 µs), keeps every latency in a preallocated slice for exact percentiles, and
  gates the live heap, `bytes_since_gc`, the p99 of the second half against the first and the
  resident set; the GC heap checks are skipped under `-prealloc` (E85) and the RSS check is
  skipped on BSD there, because the transport does not reclaim its output buffer (E115). The
  default rate is 5 000 req/s: a rate far below one connection's capacity measures the
  poller's idle wakeup instead of the request path. The numbers are E118 and E119.

  The soak found that `vix.json` segfaults under `-prealloc` (E117): `json2` initializes its
  field-info cache through a function-static on the first call, which happens inside the
  request arena and is freed with it. The benchmark route therefore builds its body with a
  `strings.Builder`, and the defect is recorded as G10 instead of being hidden by the gate.

- [x] **5.9 SSE event encoding**
  `SSEEvent{id, event, data, retry}` and an encoder that writes one `data:` line per line of
  the payload, so a value with a line break in it stays one event and cannot add a field;
  `SSESender` writes one event per `write` from a buffer it reuses, and `Response.sse_events`
  hands a handler that sender instead of a raw writer.

  **Done when:** a multi-line payload is one event, `\r\n` and a lone `\r` are line endings
  too, a line break or NUL in `id`/`event` cannot inject a field, an empty field is not
  written, `retry: 0` is distinct from unset, a negative `retry` is an error, and the cost is
  recorded as an `E*` fact.

  Delivered as `sse.v` (D132): `SSEEvent` with `encode`/`encode_into`, `SSESender` with
  `send` and `comment`, `sse_sender` to wrap the writer the adapter hands to a producer, and
  `Response.sse_events` with `SSEProducer` as the builder a handler reaches for, so the raw
  writer is the exception rather than the default. `comment` is the keep-alive a proxy needs
  and costs 11 ns (E154). `retry` is `?int` because `0` means "reconnect at once" and cannot
  share the zero value with "leave the delay alone"; veb sends `retry: -1` through vlib's
  encoder, which the format does not allow, so a negative value is refused before anything is
  written. The encoder is the framework's own: importing `net.http` for `SSEEvent` costs
  67 584 B in every program that would reuse it
  (E154). The wire format is pinned by a table test, and `sse_bench_test.v` prices the reused
  buffer at 0 B/op against 608–720 B for the split form (E154).

  **Public API:** `SSEEvent`, `SSESender`, `sse_sender`, `SSEProducer`, `Response.sse_events`.

**Public API:** `adapter.fast.new`, `adapter.fast.Fast`, `vix.stream`, `vix.sse`,
`vix.SSEEvent`, `vix.SSESender`, `vix.sse_sender`, `vix.SSEProducer`, `vix.StreamProducer`,
`vix.ScratchOpts`, `App.scratch`, `Ctx.scratch`, `vix.request_header`.

**Gate**

```
v test .
v -prod -o bin/hello build examples/hello && ./bin/hello & sleep 1 && curl -sf localhost:8080/ && kill %1
v -prod run benchmarks/e2e.v
v -prod run benchmarks/soak.v -- --seconds 60
```

**Risks:** R1 (no TLS — out of scope, D54), R2 (`reuse_ctx`), R3 (`voidptr` under GC stress,
D49), A3 (GC pauses).

**Size:** ~700 lines + ~500 lines of tests.

---

## Milestone M4 — Product (phases 6–7b)

### Phase 6 — Middleware

**Why now.** Only after the core and the adapter are stable. Middleware is the easiest layer
to cut if time runs short (R4), and the easiest to write against a frozen API.

**Depends on:** phase 5.

**Files:** one package per concern under `middleware/`, named after the concern.

- [x] **6.1 `staticfiles/`**
  Mime by extension, `ETag` (size + mtime), `Last-Modified`, `If-None-Match` → 304, `Range` →
  206, traversal guard (reject `..` after decoding, resolve symlinks), gzip (and zstd only if
  a dependency already exists), `max_age` (D15).

  **Done when:** tests cover a normal file, 304, 206 with a byte range, a traversal attempt
  (`../../etc/passwd`), and an unknown extension.

  Delivered as `serve(opts StaticOpts) !vix.Middleware` in `vix.middleware.staticfiles`, so the
  call site is `staticfiles.serve(root: 'public')!`; the package is not named `static` because
  that is a V keyword. zstd is not implemented: the only stdlib binding links a C library, which
  a dependency-free framework cannot require, so the condition in this task is unmet by design.
  The middleware answers only `GET`/`HEAD` and falls
  through for everything else, so a mount needs a catch-all route registered for both methods.
  A whole file stays a `vix.File` body; the middleware writes the validators, the cache header
  and the `304`, and **leaves `Range` to the adapter** — the `206`, the `416`, `Accept-Ranges`
  and the `HEAD` head stay in one place, `write_file` (D90, D101), which also honours `If-Range`
  (D102). The byte-range half of *Done when* is therefore covered where that code lives,
  `adapter/fast/fast_test.v`; the middleware test asserts the delegation (a `File` body and no
  status of the middleware's own) instead of re-parsing the wire.

- [x] **6.2 `logger/`**
  Method, path, status, duration, request id; pluggable sink (a function, not an interface).
  Uses `route_id` = the route **pattern** (`/api/v1/users/{id}`), never the concrete path — no
  route name needed (D39).

  Delivered as `new(opts LogOpts) vix.Middleware` in `vix.middleware.logger` (D106), so the call
  site is `logger.new(sink: logger.log_json)`. Both built-in sinks write to `out`, stderr by
  default: the default one line and `log_json` one JSON object per request with the
  timestamp, the method, the path, the pattern, the status, the duration in nanoseconds, the
  request id, the body length and the error message, and a caller passes a closure for any other
  format; the sink receives `out`, so a collector or a counting sink ignores it. The record
  carries both the concrete `path` and the matched `route` pattern, so a metric buckets by route
  and a line still names the request. The request id is read from the response header first and
  the request header second, so an id a middleware or a handler advertised is the id in the log,
  and the logger never generates one — that stays with `request_id` (6.4a). A request that never
  enters a chain (404, 405, a limit rejection, a shutdown 503) is not logged. A request whose
  handler panicked is logged by the logger's own `recover` frame as a 500 with the panic message,
  and the panic is re-thrown so the framework still renders and reports it (E138); a stack trace
  is not available at all, because `recover()` returns only the message (E107). `App.on_status`
  is the hook that sees every response, and the only one that sees a status a custom
  `error_handler` rewrites. What a line costs is measured in
  `middleware/logger/logger_bench_test.v` (E137).

  **Public API:** `new`, `LogOpts`, `LogEntry`, `LogSink`, `log_text`, `log_json`.

- [-] **6.3 `recover/`** — removed, superseded by D113.
  The dispatcher already turns a panic into a 500 under one unconditional frame, and that frame
  sits outside the chain, so it is the only one that reaches a 404, a 405, a limit rejection,
  the match and the scratch factory. Moving the policy into `middleware/` loses those paths,
  and `fasthttp` recovers nothing, so a forgotten middleware would take the process down. The
  other half of the task, a logged stack trace, is not available at all: `recover()` returns
  only the message (E107). A group that wants its own answer installs ten lines of user code,
  shown in `README.md`. 6.4b revisits the coverage half: with the global chain the core frame
  becomes the head of that chain, so a recover policy sits inside it, catches first and still
  loses no path. The package stays removed until a decision reinstates it.

- [x] **6.4a `request_id/`**
  A factory returning `vix.Middleware`, configured through an `@[params]` struct (E63):
  `pub fn new(opts RequestIdOpts) vix.Middleware`, called as `request_id.new()`.

  **Done when:** it has a test.

  Delivered as `request_id.new(header: 'X-Request-Id', force: false)` (D114). An inbound id
  of 1–128 printable ASCII bytes is reused and anything else is replaced; the id is written
  to the response before `next`, so the handler and the logger read it, and
  `Response.commit`/`keep_header` keep it through the error renderer, which still drops every
  header the failed handler wrote. Ids come from the new `vix.uuidv7` package: an RFC 9562
  UUIDv7 built from a `crypto.rand` seed and an atomic counter, with no lock and no entropy
  read per request, and a timestamp that does not follow the clock backwards. The middleware
  runs only inside the chain, so a 404 or a limit rejection has no id, as with the logger.
  Cost: E144.

  **Public API:** `new`, `RequestIdOpts`, `Response.commit`, `Response.keep_header`,
  `Response.keep_header_custom`, and `vix.uuidv7` (`Generator`, `new`, `next`).

- [x] **6.4b Global chain**
  `App.use` middleware run **around the dispatcher** instead of being baked into every route
  chain, so a request that matches no route still enters them: a 404, a 405, the automatic
  `OPTIONS`, a limit rejection and a shutdown 503. This is the change `cors` (6.4c) needs, because
  the dispatcher answers `OPTIONS` for a known path without entering a chain (D88).

  - `compose` runs once, after registration:
    `compose([core_recover, core_setup] + app.global, terminal)`.
    `compose_route` no longer prepends `app.global`, so a global middleware does not run twice and
    the chain is still assembled at registration (D43, E64).
  - The terminal is the current body of `serve_into` — the shutdown check, the limits, the
    concurrency slot and `dispatch_guarded` — so a middleware that short-circuits before it takes
    no slot. `on_status` and the expiry mark stay outside the chain.
  - `method_from(raw.method)` moves **before** the chain: `c.req.method` is set in `dispatch_into`
    today, so a middleware would otherwise see `.get` on an `OPTIONS` request. A method the router
    does not know is rendered before the chain and enters no middleware.
  - The core recover frame moves from `dispatch_guarded` to the head of the composed chain, so a
    user recover middleware installed globally catches first while the default frame stays the
    last resort — `fasthttp` recovers nothing. The scratch and concurrency slots are released in a
    `defer` in the terminal, because an inner recover can now swallow the unwind.
  - `App.use` after a route was registered now reaches that route too. The current rule ("add
    middleware before routes") is replaced and the doc comment says so.

  Adds D115–D119. D115 supersedes the global half of D43, the `OPTIONS` clause of D88, the
  frame placement of D113 and the "never enters a chain" clauses of D106 and D114.

  **Done when:** a 404, a 405, an automatic `OPTIONS` and a limit rejection each enter a global
  middleware; the chain is still composed once; a recover middleware sees a panic from a route
  chain and the default frame still answers when none is installed; the in-process request
  benchmark shows no regression beyond the noise.

  **Public API:** `App.use` added; `Router.use` removed. `Method` gains `unknown`;
  `HttpError` and `FailOpts` gain `allow`; `App.on_status` may be called more than once and
  `App.on_panic` is new; registration after `run` panics.

  Delivered as `App.chain` and `compose_chain` in `app.v`: `compose_route` lost `app.global`, the
  terminal returns the error and `serve_into` renders it once, and the core recover frame is the
  head of the chain. Four refinements over the scope above, each a decision:

  - D116: `core_setup`, the second frame, sets the deadline, takes the concurrency slot and
    leases the scratch slot before the user middleware; the terminal keeps the limits, the match
    and the timeout check. A short-circuit now takes a slot and releases it; the busy 503 is the
    one response that bypasses user middleware.
  - D117: a malformed method enters the chain as `Method.unknown` and `dispatch_into` answers
    405, so "rendered before the chain" no longer holds.
  - D118: the 405 carries `Allow` on the error and the renderer writes it after trimming the
    block, instead of committing the header block.
  - D120: registration is refused once `run` takes the adapter, reusing `serving` and costing
    nothing on the request path.
  - D121: `on_status` is a list and `on_panic` reports a recovered panic; both live on the
    `App`, not on `Ctx`.
  - D119: global middleware is registered with `App.use`; `Router` has no `use`, and `routes` no
    longer recomposes a chain that does not depend on the routes.

  `app_test.v` covers a 404, a 405, an unknown method, the automatic `OPTIONS`, a 413, a 503, a
  user recover middleware, the default frame, one composition, the deadline and scratch in a
  global middleware, a short-circuit releasing the slot, and the 405 `Allow` not committing the
  block; the logger and `request_id` tests assert that a 404 is seen. The in-process request is
  200 ns against 192 ns (E145).

- [x] **6.4c `cors/`**
  A factory returning `vix.Middleware`, configured through an `@[params]` struct (E63):
  `pub fn new(opts CorsOpts) vix.Middleware`, called as `cors.new(...)`. A preflight reaches the
  chain only once global middleware wraps the dispatcher, so this lands after 6.4b and the test
  needs no `OPTIONS` route.

  **Done when:** it has a test that covers a preflight `OPTIONS`.

  Delivered as `CorsOpts{origins, methods, headers, expose_headers, credentials, max_age}` and
  `cors.new` (D122). A granted request gets `Access-Control-Allow-Origin` on every answer, an
  error included; a granted preflight is answered `204` by the middleware before the match, so
  no `OPTIONS` route is needed, while a preflight for an unlisted method or header falls through
  to the router without a grant. The test covers a preflight, an unlisted origin, a configured
  header list, a refused method, credentials, `expose_headers`, `max_age: 0`, a grant on a 404
  and a 500, the startup checks, a preflight that precedes an explicit `OPTIONS` route, and the
  missing `Allow-Headers` when nothing is requested. `cors_bench_test.v` prices a grant and a
  preflight (E146). `HeaderName` gains the eight `access_control_*` names, so the middleware
  spells no header name as a string.

  **Public API:** `new`, `CorsOpts`; `HeaderName` gains the `access_control_*` members.

- [x] **6.4d `timeout/`**
  A factory returning `vix.Middleware`, configured through an `@[params]` struct (E63):
  `pub fn new(opts TimeoutOpts) vix.Middleware`, called as `timeout.new(...)`.

  **Done when:** it has a test.

  Delivered as `timeout.new(duration: 2 * time.second)` (D123). A handler cannot be
  interrupted, so the middleware narrows the request deadline for its scope instead of
  trying to stop it: `Request.shorten_deadline` sets the earlier of `now + duration` and
  the current deadline, and the dispatcher's existing check turns an overrun into a 504
  `request_timeout`. `remaining()` reports the narrowed budget, so a handler can pass it
  to a dependency or stop through `timed_out()`. A group budget applies only to the
  group's matched routes, a global one covers a 404 too, and a shorter application
  deadline is never extended. The 504 message is now `request deadline exceeded`,
  because the error cannot name one budget. The test covers the 504, a response inside
  the budget, the narrowed `remaining()`, the application deadline winning, the group
  boundary, a 404 and the startup panic; `ctx_test.v` covers the accessor itself.

  **Public API:** `new`, `TimeoutOpts`; `Request.shorten_deadline`.

- [x] **6.5 `staticfiles.serve_file`**
  A file a handler names, with the cache layer of a mount: `ETag`, `Last-Modified`, `max_age`
  and a `304` for a matching validator, while the body stays a `vix.File`. No request path is
  decoded and no root is checked — the path is the program's — and a path that is not a regular
  file is an error the caller renders.

  **Done when:** tests cover a served file, `max_age`, a `304` on a tag and on a date, a missing
  file and a directory.

  **Public API:** `serve_file`, `FileOpts`.

- [x] **6.6 `staticfiles`: the startup index**
  `serve(root: ..., scan: true)` walks the root once at registration and serves from a
  `URL -> file` map, so a hit is one lookup and a miss is none: no `stat`, no `real_path`.
  The index is a snapshot — a file added after registration is not served, and a replaced
  file keeps its startup validators.

  **Done when:** the scan answers the same as the per-request lookup (validators, `304`,
  the `301` on a directory, the mount prefix, `gzip`), a file added after registration is
  a miss, and the request row is measured next to the lookup row.

  Delivered as `StaticOpts.scan` and the private `static_scan`/`static_scan_dir`/
  `static_scan_index`; the request row is 671 ns against 5205 ns (E140).

  **Public API:** `StaticOpts.scan`.

- [x] **6.7 `staticfiles`: hidden names**
  `serve(root: ..., skip_hidden: true)` refuses a path segment that starts with a dot, so a
  `.env` or a `.git` under the root is neither served nor indexed. A name without an
  extension is served as usual. Off by default.

  **Done when:** both lookup modes refuse the same segment, a dot directory is not walked,
  an extensionless file is still served, and the default is unchanged.

  Delivered as `StaticOpts.skip_hidden`, the walk filter in `static_scan_dir` and the
  segment check in `static_safe_path`.

  **Public API:** `StaticOpts.skip_hidden`.

- [x] **6.8 `staticfiles`: caller-supplied encoders**
  `serve(root: ..., encoders: [...])` replaces `gzip bool`: the mount answers with any
  content coding the caller supplies, picks the one the request rates highest, and keeps
  compression off by default. The middleware imports no codec, so gzip, zstd and brotli are
  all the caller's: a mount that never compresses links none of them.

  **Done when:** a caller-supplied coding answers with its own `Content-Encoding`, a list
  falls back to the coding the client accepts, `q` beats the list order, `q=0` refuses, an
  unnamed encoder is a startup error, and the request rows are measured per coding.

  Delivered as `Encoder` and `static_select_encoder`/`static_quality`; zstd encodes the
  asset 7x cheaper than gzip but the request row drops 4%, and dropping the gzip import
  shrank an uncompressed mount by 38 368 B (E141).

  **Public API:** `Encoder`, `StaticOpts.encoders`.

- [x] **6.9 `staticfiles`: pre-compressed sidecars**
  `serve(root: ..., precompressed: [Precompressed{'zstd', '.zst'}])` answers from a file
  that already holds the encoded bytes, so a coded hit costs no CPU and the body stays a
  `File`. The coding is picked by `q`, a missing sidecar falls through to the next one, a
  sidecar beats an encoder for the same coding, and `scan` indexes the variants.

  **Done when:** a sidecar answers with its own coding and the original's type, quality
  and fallback are covered, a range gets the original, a `304` needs no sidecar `stat`, the
  index serves the same answers, a sidecar that is a directory or a symlink out of the root
  is refused, and a bad suffix is a startup error.

  Delivered as `Precompressed`, `static_pick_variant` and `static_sidecar_path`; one
  `lstat` without the index and none with it (E142).

  **Public API:** `Precompressed`, `StaticOpts.precompressed`.

- [x] **6.10 `staticfiles`: allocation-free `Accept-Encoding`**
  `static_quality` splits the header twice — `split(',')` over the entries and
  `split(';')` over each one — so every coded request allocates two arrays before it knows
  which coding to use. E141 measures 337 ns/op for the browser value, and in the
  `scan+sidecar` row it is 449 of 1115 ns, more than the second index lookup (E142).

  Scan the header in place instead: iterate the byte slice, compare a token to the coding
  name without `to_lower` (ASCII case folding only when the fast compare misses), and parse
  `q=` with `strconv`, so the whole negotiation is allocation-free. The rule stays the one
  D111 and D112 describe: an explicit entry beats `*`, `q=0` refuses, a tie keeps the
  configured order.

  **Done when:** every existing negotiation test passes unchanged, the identity path is
  untouched, and the new cost is recorded as an `E*` fact with the command and flags.

  Delivered as an in-place scan in `static_quality`: an entry, its token and its parameters
  are byte ranges, `accept_trim`/`accept_token_is`/`accept_lower` read them without a
  substring, and `q` is parsed from a `substr_unsafe` view. Every existing negotiation test
  passed unchanged; three were added for what the rewrite touches and the split form did not
  pin — an explicit entry over `*`, a case-insensitive token with the `x-gzip` alias, and a
  malformed `q`. The benchmark row now reports the heap delta of its own loop, so
  `0 B/op` is measured, not asserted. The browser value drops from 475 ns/op and 544 B/op
  to 39 ns/op and 0 B/op, and the coded request from the index from 1115 to 871 ns (E149).

  **Public API:** unchanged.

**Gate**

```
v test .
v -prod run benchmarks/middleware.v
```

**Size:** ~700 lines + ~600 lines of tests.

---

### Phase 6b — Request body

**Why now.** The adapter hands the dispatcher one `[]u8` and nothing else, so a transport
that streams cannot exist: there is no seam to stream into, and `body_str` is the only
accessor. Adding the seam after v0.1 means breaking the public API, and adding it after a
streaming adapter exists means two request paths. The multipart parser has the same
property: it can be written once, over a stream, or rewritten later.

**Depends on:** phase 5 (the adapter contract) and phase 6 (the limits, D82).

- [x] **6b.1 Body source and accessors** (D124)
  `RawRequest.source BodySource` replaces `RawRequest.body`; `Buffered`/`Streaming`,
  `body_length()`, `body_taken`; `Request.body_reader() !io.Reader` and
  `body_str() !string`; `raw_body()` removed; the dispatcher checks `body_length()`; the
  test client gains `stream_body(chunk)` so the streaming path is testable without a socket.

  **Done when:** `v test .` is green, a streamed body split across chunk boundaries reads
  the same bytes as a buffered one, a streamed body over `max_body_size` is a `413`, a
  second read is a `500`, and the sizes and the cost are recorded as `E*`.

  **Public API:** `BodySource`, `Buffered`, `Streaming`, `RawRequest.source`,
  `RawRequest.body_length`, `Request.body_reader`, `Request.body_str` (now `!string`),
  `vix.test.Client.stream_body`.

- [x] **6b.2 `io.Writer` for stream producers** (D125)
  `StreamWriter` is removed and `StreamProducer = fn (mut w io.Writer) !`; the adapter's
  writer reports the count and writes everything or errors.

  **Done when:** the socket stream tests pass unchanged and `v doc` builds.

  **Public API:** `StreamProducer` (signature changed), `StreamWriter` (removed).

- [x] **6b.3 `multipart/form-data`**
  An incremental parser over `io.Reader` that yields parts in wire order, all or nothing:
  a malformed body is a `400`, never a truncated list. `c.req.multipart() !Multipart`,
  `Part{name, file_name, content_type, data []u8}` and `Part.save(dir) !string` that
  sanitises the file name. A buffered body is parsed in place, so a part is a view into the
  adapter's slice and nothing is copied; a streamed body is read under the same
  `max_body_size` the dispatcher applies, so there is no second set of limits *(the storage
  of a streamed part is superseded by 6b.7 and D131)*. `vlib/mime/multipart` is not used: it
  takes the whole body as a `string`, returns a list without an error, has no limits and
  copies every part.

  A streamed part is materialised in memory under `max_body_size`, like a buffered one *(a
  disk-backed upload is added by 6b.7, D131)*.

  **Done when:** a chunked body split at every boundary offset parses identically, a
  malformed body is a `400`, an over-limit body is the `413` the dispatcher already owns,
  `save` refuses a name that escapes `dir`, and the parser is benchmarked as an `E*` fact.

  Delivered as `multipart.v` with `Multipart`, `Part` and `Request.multipart`, a scanner
  that walks the body bytes once and views each part in place, and `Part.save`, which refuses a
  name with a separator, a NUL byte, a colon or a dot segment. `Content-Type` and
  `Content-Disposition` are scanned as byte ranges and only the strings a part exposes are
  copied, so a two-part form allocates its parts slice and those strings and nothing per part
  body; `multipart_find` searches with the stdlib
  byte scanner, because a V array slice is a copy and the first per-byte version cost 54 µs
  for a 64 KiB part (E150). The tests cover a buffered body, the same form split at every
  offset, preamble and epilogue, empty and binary parts, an escaped file name, six malformed
  bodies, a missing or bad `Content-Type`, the 413 on both sources, the 500 on a second
  read, and `save`; `multipart_bench_test.v` prices the parser, the buffered accessor and
  the streamed accessor. `Multipart.field` and `Multipart.file` are the named lookups over
  the slice, so the common one-field/one-file handler does not write the loop (D129).

  **Public API:** `Multipart`, `Part`, `Multipart.field`, `Multipart.file`,
  `Request.multipart`.

- [x] **6b.4 Body docs and example**
  A README section on reading a body (`body_str` vs `body_reader`) and
  `examples/upload`: a form field and a file saved to a temp directory.

  **Done when:** `v check-md .` is green, the example builds under `-prod`, and the
  limitation (the `fasthttp` adapter buffers the whole body; there is no streaming adapter
  yet) is stated in `README.md`.

  Delivered as the *Reading a body* section of `README.md` and `examples/upload`, split into
  `build` and `main` like the testing guide asks. The route reads a `multipart/form-data`
  form, answers a missing file part with a `400`, saves the part under the temp directory
  through `Part.save` and replies with the field, the path and the size. The section names
  the limitation: the adapter buffers the body before the handler runs, so `body_reader`
  saves no memory yet, and there is no streaming adapter.

  **Public API:** unchanged.

- [x] **6b.5 `Request.json` for a JSON body** (D128)
  `user := c.req.json[User]()!` decodes the body as JSON without the copy a handler writes
  by hand today, `json2.decode[User](c.req.body_str()!)`: a buffered body is decoded from a
  view of the adapter's slice, a streamed one through `body_str`, which already reads under
  the limit. The view stays internal — no `Request.body_view` — because the decoder is the
  only consumer that needs it.

  A body that is not JSON is a `400 invalid_json` of the framework's own, with the decoder's
  message in the problem body, which `render_problem` shows only in dev: passing the
  decoder's error through would answer a client's mistake with a `500`. The accessor
  consumes the body exactly like `body_str`, whatever the source: a rule that depended on
  which adapter is installed would make a handler that works on the buffered adapter break
  on a streaming one, which is the move this phase exists for.

  **Done when:** a buffered and a streamed body of the same bytes decode to the same value,
  a malformed body is a `400 invalid_json` on both sources, the view path is measured as an
  `E*` fact against the hand-written form, and `sizeof(Ctx)` is unchanged.

  Delivered as `Request.json[T]` in `body.v`: a buffered body is decoded from a view of the
  adapter's slice and a streamed one through the body reader, so neither adds a field to
  `Request` and `sizeof(Ctx)` stays 384 B. Both sources consume the body the same way, and a body
  that is not JSON is the framework's `400 invalid_json`. `json_bench_test.v` prices the view
  against `json2.decode[T](c.req.body_str()!)`: 519–534 against 622–638 ns/op and 528 against
  624 B/op on a 96-byte body (E153).

  **Public API:** `Request.json`.

- [x] **6b.6 Body drain contract** (D130)
  A streamed body is handed to the handler, not necessarily read to its end, so an adapter
  that reuses a connection must know what is left on the wire and have a way to drop it.
  `RawRequest.body_drained()` answers the first question and
  `RawRequest.discard_body(limits)` the second; `LimitReader` marks the body drained at its
  end and never on the limit error, and `serve_into` re-arms the mark per request. The
  `Server` contract now says that an adapter must drain or close, and `FakeServer` in
  `server_test.v` does exactly that.

  **Done when:** a partial read is not drained, reading to the end is, `discard_body` reads
  the rest, an over-limit drain is the `413` the handler would see, and the mark does not
  survive a reused `RawRequest`, and the body limit is one budget across the handler's read and
  the drain. — met by `body_test.v` and `server_test.v`; `RawRequest` grows to 272 B and
  `serve_into` stays at 197–199 ns (E151).

  **Public API:** `RawRequest.body_drained`, `RawRequest.discard_body`.

- [x] **6b.7 Streamed parts spill to disk** (D131)
  A streaming adapter cannot hold a large upload in memory, and `max_body_size` bounds a body,
  not the memory it costs. A streamed `multipart/form-data` body is parsed as it arrives: a
  part stays in the parser's buffer, so a part under the threshold is a view, and a *file*
  part over it is written to an exclusive temp file and dropped from the buffer. The buffered
  path is unchanged — parsed in place, every part a view, no temp file.

  `MultipartOpts{memory_threshold, temp_dir}` is deployment config through `Options.multipart`
  and `App.multipart`, defaulting to 1 MiB and `os.temp_dir()`. `Part` gains `path` and `size`,
  `data` holds bytes only when the part stayed in memory, and `Part.bytes()` and `Part.save`
  work for either storage. The request removes a spilled file after the handler, so a handler
  that wants it must save or move it before returning. A plain field never spills.

  **Done when:** a streamed file part over the threshold is on disk and reads back, one under
  it is in memory, a field is never spilled, `save` copies a spilled part, the temp file is
  gone after the request, a malformed streamed body is still a `400`, and the streamed row
  stays within 20% of E150 — met by `multipart_test.v` and `multipart_bench_test.v`, with the
  numbers in E152. The parser keeps the part in its buffer and copies the smaller of the part
  and the tail at a boundary, which is what keeps the row at 11.7–12.6 µs against 11.2 µs for
  the path that read the whole body; `RawRequest` grows to 320 B.

  **Public API:** `MultipartOpts`, `Options.multipart`, `Part.path`, `Part.size`,
  `Part.bytes`.

**Gate**

```
v test .
v -prod run benchmarks/dispatch.v
env VIX_BENCH=1 v -prod test query_bench_test.v
```

**Size:** 6b.1 ~200 lines, 6b.2 ~40 lines, 6b.3 ~500 lines + tests, 6b.4 ~80 lines,
6b.5 ~60 lines + tests, 6b.6 ~40 lines + tests, 6b.7 ~250 lines + tests.

---

### Phase 7 — Examples, docs, benchmarks, CI

**Why now.** D21 defines "done" as code + tests + README + examples + `v doc` + benchmarks +
CI. This phase produces the artifacts an outside user actually sees.

**Depends on:** phase 6.

- [x] **7.1 Examples**
  - `examples/hello` — 15 lines, one route, no enum, no controller.
  - `examples/api` — controllers, per-module route enums, pipelines, `path_for`/`url_for`,
    `ctx.app[App]()`, error rendering. It splits `build` from `main` and ships a `_test.v` that
    drives the real routes through `vix.test`, so the split is demonstrated, not just described.
  - `examples/static` — static middleware + a file response.
  - `examples/middleware` — a third-party-style middleware module (`acme/middleware/`) configured
    at all four levels (D42).

  Each example is a separate `main.v` that builds with `-prod`.

  Delivered as four programs. `hello` is the one-route program a reader starts from. `api` splits
  `build` from `main`, keeps two controllers in their own modules (`users`, `posts`), each with
  its own `Route` enum, mounts them under one group with an `api` pipeline, and its `main_test.v`
  drives the same routes through `vix.test` — the index links, the group prefix, a 404 and a 400
  problem document, a created post, an empty title, a malformed JSON body and the HTML error page.
  `posts.Route` carries two names on one path (`index` for the list, `create` for the form),
  because a route name indexes one route. `static` mounts `public` under `/assets` with `App.use`
  and answers `/` with a `vix.File` body, so the adapter ranges it and the mount supplies the
  validators; `@DIR` keeps the asset path independent of the working directory. `middleware`
  exports `tag` and a `@[heap]` `Counter` from `acme/middleware`, installed as the global chain,
  a pipeline, group middleware and route middleware: `GET /api/count` answers with four
  `X-Trace` values in chain order and the counter's number, and the header is committed, so it
  survives the error render of a 404.

- [x] **7.2 README**
  Pitch, install, 20-line quickstart (with the `build`/`main` split, so the first test a user
  writes uses the routes the binary serves), then the three things that bite people:

  1. closure captures must be listed (`fn [users]`, E56);
  2. controllers need `@[heap]` (E76);
  3. no TLS in 0.1 — run behind a proxy (D54).

  Plus links to `SPECIFICATION.md` and `ROADMAP.md`.

  Delivered as the *Install*, *Quickstart* and *Things that bite* sections. The quickstart is the
  `hello` example with `build` split out, and the test snippet next to it was compiled and run
  before it was written down. The install section names the checkout path only: vix is not on
  VPM until 11.3 publishes it. The panic-recovery section named `r.use`, which D119 removed; it
  names `app.use` now.

- [x] **7.3 Benchmarks**
  `benchmarks/` — ctx, dispatch, middleware, e2e, soak; the router bench stays a root-module
  `router_bench_test.v` because the matcher is private (2.7); a `make bench` script; numbers
  copied into `SPECIFICATION.md`. Which home a benchmark gets is decided by what it must
  reach, never by widening the API — see *Benchmarks* in `CONTRIBUTING.md`.

  Delivered as the `bench` flow of `make.vsh`: the six `benchmarks/` programs (`ctx`,
  `dispatch`, `middleware`, `links`, `scratch`, `e2e`) with `v -prod run`, then the twelve
  `VIX_BENCH`-gated `*_bench_test.v` files with `v -prod -stats test` under the same `-path`
  mapping the gate uses, because half of them live outside the root module. It stops at the
  first failure. The soak is a separate `soak` flow with its own 60 s budget, so the benchmark
  sweep is not a minute longer than it has to be. Every program's number was already in
  `SPECIFICATION.md` when the flow landed; the run reproduces them (dispatch 197–203 ns,
  `sizeof(Ctx)` 384 B, three middleware layers 9 ns).

- [x] **7.4 CI**
  linux + macos; `v fmt -verify`, `v vet -W`, `v check-md`, `-prod` build of every
  example, `v -prod test .`,
  the soak test with a short duration.

  Delivered as the `gate` job: the matrix and `v make.vsh check` were already there, so the
  task added `v -prod test .`, a 20 s soak run (the 60 s one stays local; a ten-second run is
  moved by a single collection) and narrowed `paths-ignore` from `benchmarks/**` to
  `benchmarks/compare/**`, because the soak is now part of the job and a change to it must
  run it, while the cross-framework comparison needs `veb` and Go.

**Gate**

```
v fmt -verify . && v vet -W . && v test . && v check-md . && \
for e in examples/*; do v -prod -o bin/$(basename $e) build $e; done
```

**Size:** ~600 lines of examples and docs.

---

### Phase 7b — Hot-path allocations

**Why now.** E146 measures **96 B/op** on an in-process request with no middleware, and none of
that row is the handler: the method is copied on every request, `header()` copies every header
in the block, and a fresh `Ctx` grows its slices from nil. Every phase after this one records
numbers on the same path, so the floor is fixed before M5 builds on it.

**Depends on:** phase 7 (the benchmarks exist) and phase 6b (the body path is where the last
copies were).

**Files:** `tree.v`, `ctx.v`, `header.v`, `app.v`, `adapter/fast/fast.v`, `test/client.v`,
`benchmarks/dispatch.v`, tests.

- [x] **7b.1 The method is read from bytes** (D140)
  `method_from`/`request_method` take `[]u8` and fold the name in place, so `serve_into` stops
  building a string per request (`app.v:525`). `Method.str()` keeps returning a string; the
  reverse direction is unchanged.

  **Done when:** a route that reads no headers, params or body reports 0 B/op in
  `benchmarks/dispatch.v`; a malformed method still enters the chain as `Method.unknown` (D117). —
  met by `benchmarks/dispatch.v` and `tree_test.v`.

  Delivered with the second copy the row needed gone: `Trie.child` keys a static segment with a
  view of the path instead of `seg.bytestr()`, so the no-read route reports **0 B/op** against
  **48 B/op** and the param row **32 B/op** against 96, with the dispatcher at 178–185 ns/op
  against 197–198 (E155). The fold goes into a `[7]u8`, so an empty or over-long name is rejected
  before the buffer is read and still enters the chain as `Method.unknown`; registration copies
  the string once at startup with `method.bytes()`.

- [x] **7b.2 `header()` borrows before it copies** (D140)
  `header_custom` scans the raw block with `find_raw_header` and copies only the matched value;
  the full `[]HeaderKV` is materialized only when `c.req.headers` is read. The signature and the
  "first value wins" rule do not change.

  **Done when:** a 20-header request that reads one header allocates one string instead of 40,
  and a test pins that `c.req.headers` is still the full list after a `header()` call. — met by
  `ctx_test.v` and `query_bench_test.v`.

  Delivered as the borrowed lookup plus the accessor that builds the list: `header_custom`
  returns `find_raw_header(...).bytestr()`, so a hit copies one value and a miss copies nothing,
  while `Request.headers()` fills the backing slice on its first call and reuses it afterwards.
  The field and the accessor share the name `headers`: an adapter seeds the field (7b.3), and the
  method is the lazy reader. The 20-header rows are **16 B/op** for a hit and **0 B/op** for a
  miss against **640 B/op** for the split form, which is also slower (390 against 760 ns for the
  16th header), so the borrow wins on both numbers (E156). On a realistic 12-line block the
  borrow wins for one or two reads, is level at three and loses from four, so `header_custom`
  reads the list once `headers()` has built it: the default stays the borrow and a multi-read
  caller opts into the split with one call.

  **Public API:** `Request.headers()` (the backing field keeps the name for an adapter to seed
  it, as 7b.3 needs).

- [x] **7b.3 The adapter may pre-seed the request slices** (D139)
  An adapter (and the test client) hands the `Ctx` per-worker arrays before `serve_into`:
  `c.req.headers = w.header_kvs[..0]`, the same for `params` and `state`. `reset()` already
  clears without dropping the backing array, so the contract is "len 0, capacity N; the core
  fills and clears it". `adapter/fast` seeds `resp.headers` today and nothing else (`fast.v:135`).

  **Done when:** a request that reads headers, carries two route params and sets one `set[T]`
  allocates 0 B for those slices, the contract is a doc comment on `Ctx`, and `v test .` is
  green. — met by `app_test.v` (the arrays keep their `data` pointer across two requests) and
  `benchmarks/dispatch.v` (a fresh `Ctx` on a route that reads nothing is 0 B/op).

  Delivered as three `Worker` fields next to the response header block: `handle_request` seeds
  `req.params`, `req.headers` and `req.state` from them and stores the slices back after the
  response, under `$if !prealloc`, because an array grown inside the request arena dies with it.
  The contract lives in the `Ctx` doc comment: the length a caller hands over does not matter
  (`serve_into` clears the slices first), the capacity does. The measurement is **544 B/op**
  through a fresh `Ctx` against **144 B/op** seeded, so the three arrays cost **400 B/op**
  (E157), and **45 ns/op** of the request's **508 ns** (E158); the in-process test client needed
  no change, because it already serves every request through one `Ctx` and so already keeps the
  capacity.

**Gate**

```
v -prod run benchmarks/dispatch.v
env VIX_BENCH=1 v -prod test .
```

**Size:** ~120 lines + tests. The B/op of the no-middleware row is recorded as an `E*`; a
regression over 20% blocks the phase.

---

## Phase 7c — Downstream ergonomics

**Why now.** A downstream application (`waifulist2`) wrote its own form loader, its own
`Set-Cookie` parser and its own cookie jar, and could not register a group root without
duplicating the prefix outside the closure. None of those is a feature of the application; each
is a hole in the framework's request and test surface. The phase closes them before M5 adds more
surface that would have to keep the same workarounds.

**Depends on:** phase 6b (the body path and `multipart`), phase 7b (the context budget is
measured).

**Files:** `form.v` (new), `ctx.v`, `group.v`, `router.v`, `response.v`, `test/cookie.v` (new),
`test/client.v`, `test/response.v`, `state.v`, tests, benchmarks.

- [x] **7c.1 A form is one accessor over both encodings** (D148)
  `Request.form() !Form` parses urlencoded and multipart bodies into `Form{fields, files}` and
  caches the result in `Request.form_ptr`; `Form.value(name) ?string`, `Form.has(name)` and
  `Form.file(name) ?Part` are the accessors. A body of another type is `400 invalid_form`; a
  request with no body is an empty form; the body is read once, like `body_str`/`multipart`.

  **Done when:** both encodings, an empty form, a non-form body and a second read are pinned by
  tests, and the cached/parse rows are recorded in `form_bench_test.v`. — met by `form_test.v`
  and E170.

  Delivered with the pointer field and not a state entry: both layouts fit the same 512 B Boehm
  block, so the default build pays no per-request allocation (E169), and the request path does
  not move. `value` returns `?string` so a missing field and an empty one stay distinct.

- [x] **7c.2 A group registers its root with an empty target** (D149)
  `g.get('', h)` registers the group prefix itself; `g.get('/', h)` keeps the trailing slash and
  registers `prefix + '/'`; `r.get('', h)` on the top-level router stays an error. The rule is in
  `Router.register`, so every verb and `handle` follows it.

  **Done when:** the root, the trailing-slash spelling, a nested root and the top-level refusal
  are pinned by `group_test.v`.

- [x] **7c.3 `Response.file()` sets the guessed MIME type** (D150)
  `file(path)` assigns `c.content_type = mime_for(path)`; `content_type_set` stays false, so an
  explicit `Content-Type` header still wins, and an unknown extension is
  `application/octet-stream`.

  **Done when:** a snapshot and the in-process client see the type the adapter writes, and a
  test pins that an explicit header overrides it. — met by `response_test.v` and
  `test/client_test.v`.

- [x] **7c.4 The test client has an opt-in cookie jar** (D151)
  `Client.cookie_jar(true)` stores `Set-Cookie` between requests, `Client.clear_cookies()` drops
  the jar and the one-request cookies, and `TestResponse.cookies() []Cookie` parses every
  `Set-Cookie` value. Path matching, default path, `Max-Age`/`Expires` deletion and the explicit
  `cookie()` override are the browser rules the in-process client can honor; `Domain` and
  `Secure` are recorded, not filtered.

  **Done when:** the jar-off default, a session cookie, a path-scoped cookie, deletion by both
  attributes and the explicit override are pinned by `test/cookie_test.v`.

- [x] **7c.5 The two accessor contracts are written down**
  `Request.set` says that a value must outlive the request and that `&T{}` is heap-allocated,
  while a pointer to a stack local is not rejected and dangles. `Response.text` says that its
  content type is the builder default and an explicit `Content-Type` header wins. No runtime
  check is added: the compiler cannot prove the lifetime, and a check would cost the hot path.

  **Done when:** `v doc` renders both comments and the comments state the contract, not the
  implementation.

The four tasks below landed after the phase was closed, and the appendix counts them here.

- [x] **7c.6 The redirect guard** (D153)
  `url.local_path(raw) ?string` returns `raw` only when it is a local path a redirect may target
  — a single leading `/`, no backslash, no byte below `0x20` and no `\` — and the root
  re-exports it as `safe_return_to`, so an open redirect is refused at the one place a handler
  would build it.

  **Done when:** a local path passes and a scheme, a protocol-relative `//host`, a backslash and a
  control byte are refused. — met by `url/url_test.v`.

- [x] **7c.7 The raw request target** (D154)
  `Request.target()` returns the origin-form target the client sent: the path and, when the query
  is not empty, `?` plus the query string. It is neither decoded nor normalized, so a redirect
  back to the same place keeps what the client wrote.

  **Done when:** a bare path, a path with a query and a bare `?` are pinned. — met by
  `ctx_test.v`.

- [x] **7c.8 `delete_cookie`** (D155)
  `Response.delete_cookie(name)` expires a host-wide cookie: an empty value and `max_age: -1`
  under `path: '/'`, the shape a caller would write with `set_cookie`. A cookie with a `Path` or
  `Domain` of its own still needs an explicit `set_cookie`.

  **Done when:** the deletion carries the expiry and the path a browser matches on. — met by
  `response_test.v`.

- [x] **7c.9 Seeding the cookie jar** (D156)
  `Client.set_cookie(name, value, opts CookieOpts)` seeds the jar under the same path and expiry
  rules a response follows, and turns the jar on, because a seeded cookie that is never sent is
  the failure the method exists to prevent.

  **Done when:** a seeded session cookie is sent on the next request and a seeded cookie with a
  `max_age` expires like one from a response. — met by `test/cookie_test.v`.

**Gate**

```
v test .
env VIX_BENCH=1 v -prod -stats test form_bench_test.v
v -prod run benchmarks/dispatch.v
v -prod run benchmarks/e2e.v
```

**Size:** ~450 lines of code + tests. `Ctx` is 392 B; the 8 B fit the same allocator block under
the default GC (E169), and the form parse is 2144 B/op on a 70 B body (E170).

---

## Milestone M5 — Long-lived connections (phases 8–10)

*M5 runs before the release: phase 11 is the last step of v0.1.0, and its API review covers
everything M5 adds. The decision ids in parentheses are reserved by this plan — the normative
text lands in `SPECIFICATION.md` with the task that implements it, as the global rules require.*

**Why.** D20 defers WebSocket and D85 documents that an SSE stream holds a worker for its whole
body, because a `Stream` producer runs inside the handler. Both are the same missing primitive:
a handler must be able to take the connection away from the adapter, and the worker must be free
before the protocol starts. No middleware can add that — the connection belongs to the adapter,
which writes the response after the chain returns.

**Runtime order.** The primitive is one API (`Ctx.takeover`/`Ctx.detach`); the runtime behind it
is a separate choice. The order is `spawn` (phase 8), the framework's own reactor (phase 9),
protocols on the reactor (phase 10). When V gains green threads (R9, D65), `vix/rt` swaps its
implementation and no handler changes; the hub stays for connection counts where a task per
connection is the wrong shape.

### Phase 8 — Ownership transfer

**Why now.** Everything else in M5 needs it: WS, SSE without a worker, custom protocols, and the
test client's ability to exercise a takeover without a socket.

**Depends on:** phase 5 (the adapter owns the fd) and phase 6b (a detached handler must not read
the request body after it returns).

**Files:** `conn.v` (new), `ctx.v`, `response.v`, `resp_head.v`, `app.v`,
`adapter/fast/{fast.v,write.v}`, `test/{client.v,response.v}`, `rt/` (new), tests.

- [x] **8.1 `Conn`, `Takeover`, `Ctx.takeover`/`Ctx.detach`** (D133)
  The core names the contract and never imports `net`: `pub interface Conn` with
  `read(mut []u8) !int`, `write([]u8) !int`, `close() !`, `set_read_timeout` and
  `set_write_timeout`. `&net.TcpConn` satisfies it, and an adapter may return a wrapper that
  adds the `close` semantics. `close` is documented as safe from another thread and as
  unblocking a pending read, which is what lets a shutdown stop a detached handler.
  `pub enum Takeover { none, takeover, detach }` lives in the `Response` padding, so `Ctx` stays
  at 384 B and `Response` at 128 B (E143); the adapter-owned connection lives in
  `RawRequest.conn` (+16 B per worker, nothing per request). `Ctx.takeover() !Conn` marks the
  response and returns the connection; `Ctx.detach() !Conn` marks it as outliving the handler;
  `Ctx.conn() ?Conn` reads it without taking it. A request without a connection — the in-process
  client, a second adapter — is an error, not a nil dereference. `on_status` is skipped for a
  takeover: the chain produced no response, and a hook that rewrote it would write into
  something nobody sends. Full hijack is the contract: the handler writes the status line, the
  headers and the blank line itself, so the serializer gains no exception for `101`,
  `Connection` or `Upgrade` (D83 stays intact).

  **Done when:** a test asserts `sizeof(Ctx) == 384`, `sizeof(Response) == 128` and
  `sizeof(RawRequest) == 336`; a handler that calls `takeover` gets a `Conn`, the adapter writes
  nothing and `on_status` does not run; a handler on the in-process client gets the documented
  error.

  Delivered as `conn.v` (D133): the `Conn` interface in a `mut:` block, so `&net.TcpConn`
  satisfies it unchanged, `Takeover`, and `Ctx.takeover`/`detach`/`conn`. The mark is a field of
  `Response` in the padding after `content_type_set` and is read through
  `Response.takeover_mode()`; the connection is `RawRequest.conn` with a nil default, so neither
  half grows and no `RawRequest` literal has to name it. `App.finish` skips the `on_status` hooks
  when the mark is set, and a second claim is an error rather than an overwrite, so a `detach`
  that a later `takeover` would turn into a close cannot happen. "The adapter writes nothing" is
  8.2's half: here the proof is that the core marks the response, hands the connection over and
  skips the hooks. Sizes and the unchanged 178 ns/op dispatch are E159.

  **Public API:** `Conn`, `Takeover`, `Ctx.takeover`, `Ctx.detach`, `Ctx.conn`,
  `RawRequest.conn`, `Response.takeover_mode`.

- [x] **8.2 The fast adapter hands the connection over** (D134)
  `map_request` fills `raw.conn` with the adapter's wrapper over `client_conn_fd`
  (non-blocking, read and write timeouts set, `close` doing `shutdown` then `close`);
  `handle_request` checks `resp.takeover_mode()` **before** it looks at the body, so a panic after a
  takeover closes the connection instead of writing a 500 over a half-written response.
  `takeover` sets `ctl.takeover_mode = .manual` and closes the connection when the handler
  returns; `detach` does the same and does not close it. The request arena is freed after the
  handler returns in both modes, so a detached handler must copy anything it keeps; the adapter
  writes nothing into the connection buffer, which is what keeps the reactor from reordering a
  takeover behind a pipelined response.

  **Done when:** socket tests cover an echo handler that reads and writes through the `Conn`, a
  takeover whose connection is closed by the adapter, a detached connection that survives the
  handler's return, a panic after the takeover that leaves the connection closed and no 500 on
  the wire, and a client that hangs up mid-echo; `benchmarks/e2e.v` records the hot-path cost of
  the added branch as a new `E*`, and a regression over 20% blocks the task.

  Delivered as the worker-owned wrapper plus the branch before the body switch: `map_request`
  attaches a `ConnWrap` over `client_conn_fd`, reused while the descriptor does not change and
  rebuilt only when it does, so a keep-alive request allocates no connection. A `takeover` marks
  the response control `.reusable` with `should_close`, so the reactor closes the descriptor it
  still owns after the handler returns; a `detach` marks it `.manual`, and the worker drops its
  wrapper so the next request cannot overwrite the descriptor under the detached writer. The
  arena is left and freed in both modes. The four socket tests cover the echo through the `Conn`
  and the adapter's close, the detached reply written after the handler returned, the panic
  after a takeover that leaves no 500 on the wire, and the client that hangs up mid-echo while
  the worker keeps serving. The e2e rows overlap the previous commit (79.3–80.2 us/op against
  78.9–85.3), recorded as E160.

  **Public API:** none (the adapter implements the core contract).

- [x] **8.3 The test client can supply a connection** (D133)
  `test.MemoryConn` implements `vix.Conn` over two buffers: writes are recorded, reads come from
  a queue the test fills, and `close` marks it closed. `Client.attach_conn(conn)` puts it on the
  request and `TestResponse.conn()` returns it, so a handler that takes over is tested by
  comparing bytes, not by opening a socket. A test that attaches no connection keeps the
  documented error of 8.1.

  **Done when:** a handler that writes a head and a body through `MemoryConn` is asserted
  byte-for-byte, a handler that reads from it sees the bytes the test queued, and a test that
  detaches proves the connection is not closed by the client.

  Delivered as `test/conn.v` (the buffer-backed `Conn`, with `reads` as the queue
  the test fills) plus the `Client.conn` field: `attach_conn` puts the connection
  on the next request's `RawRequest.conn`, `send` hands it to `TestResponse` and
  drops it from the client, so a connection travels with exactly one request.
  `TestResponse.conn()` returns `?vix.Conn`, the same value the handler saw, and
  `none` for a request sent without one. The tests assert the handshake bytes
  byte-for-byte, a handler that reads what the test queued, a detached connection
  the client leaves open, the documented 500 for a takeover without a connection,
  and that the connection does not survive the response.

  **Public API:** `test.MemoryConn`, `test.Client.attach_conn`,
  `test.TestResponse.conn`.

- [x] **8.4 `vix/rt`: the spawn runtime** (D135)
  Until V has green threads, one OS thread per detached connection is the runtime. `rt.serve`
  wraps the handler so every app does not hand-roll it: one recover frame (a panic in a WS loop
  must not take the process down), `close` in a `defer`, the error logged, and the connection
  registered with the application before the handler runs and released after it. `App` gains a
  tracked set, and `App.stop` closes every tracked connection (the `close` contract of 8.1
  unblocks a pending read) and waits for the threads, bounded by `shutdown_timeout`; a
  connection that outlives the bound is named in the log, like a request that outlives it
  today. The registry is a mutex and a slice touched only on detach and on shutdown, so a
  request that never detaches pays nothing.

  **Done when:** a detached handler that blocks in `read` is stopped by `App.stop` within the
  timeout; a panic in a detached handler is logged and does not kill the process; a soak of 200
  spawned connections records RSS and thread count as a new `E*`; `v test .` is green with the
  `no-thread-state` flow (the registry belongs to `App`, not to the process).

  Delivered as `rt/rt.v` plus the registry in `detached.v`: `rt.serve` registers the
  connection, spawns one thread and returns; the thread runs the handler inside one recover
  frame and releases the connection when the handler ends. The registry is a map keyed by the
  registration id, so a release is a lookup and not a scan of every connection; the id and not
  the connection is the identity, because an interface compares its value. The connection is
  closed in exactly one place: a shutdown marks and closes every entry first, so the handler's
  release closes nothing twice, and a release that wins the race closes the socket itself.
  `track_detached` fails once the shutdown started, without taking or closing the connection,
  so the handler still owns it and can write the 503 itself, and a shutdown never returns
  before a handler it did not count. `serve` returns that error, and it stops logging a
  handler error while the application is shutting down, because the shutdown's own close is
  the expected end of the stream.
  `settle` is the shutdown work: it closes the detached connections first, so a handler blocked
  in a `read` returns while the requests drain, then waits for both inside one deadline, so the
  whole shutdown is bounded by `shutdown_timeout`. `App.stop` adds the adapter to it, and
  `run`'s defer uses it when the adapter returns without a stop, so a returning `run` leaves no
  detached thread behind. The tests drive a real TCP pair: a blocked read is stopped by `stop`
  in milliseconds, a panic is contained and the socket still closes, a connection handed over
  after the shutdown is refused, a handler that ignores the close is reported at the deadline,
  and a counting connection proves the shutdown-plus-release closes once.
  `benchmarks/rt_soak.v` records 200 connections as one thread and ~36 KB of resident set each
  (E161).

  **Public API:** `rt.serve`, `App.track_detached`, `App.release_detached`, `App.detached`
  (read-only count), `App.shutting_down`.

- [x] **8.5 `rt.sse_head`** (D138)
  A full hijack means the handler writes the head, and an SSE head is the one head a handler
  must not hand-assemble: `text/event-stream`, `Cache-Control: no-cache`, `Connection: close`,
  no `Content-Length`, no chunked framing. `rt.sse_head(status int, headers []vix.HeaderKV) ![]u8`
  builds it through `vix.HeaderName` spellings and rejects a name or a value with a line break.
  `SSEEvent.encode_into` (D132) writes the body into the connection.

  **Done when:** the bytes are pinned by a table test, a header with `\r` or `\n` is an error,
  and a `MemoryConn` test serves three events and closes. — met by `rt/sse_head_test.v`.

  Delivered as `rt/sse_head.v`: the status line and the three fixed headers, written through
  `vix.HeaderName` spellings, then the caller's headers in order, then the blank line. A name
  or a value with a line break, an empty name, the four headers the head owns (`Content-Type`,
  `Connection`, `Content-Length`, `Transfer-Encoding`) and a status outside 200–599 are errors,
  so a caller cannot change the type or the framing of the stream. The status phrase is pinned
  separately; an unknown code gets `Unknown`, which is advisory because a client reads the
  number. A `test.MemoryConn` receives the head, three encoded events and the close. The
  phrase table is a second copy of the adapter's private one — a submodule cannot reach the
  serializer — and only the phrase is duplicated.

  **Public API:** `rt.sse_head`.

**Gate**

```
v test .
v -prod run benchmarks/e2e.v
env VIX_BENCH=1 v -prod test .   # the adapter's hot path
```

**Size:** 8.1 ~150 lines + tests, 8.2 ~120 lines + socket tests, 8.3 ~80 lines + tests,
8.4 ~150 lines + tests, 8.5 ~60 lines + tests.

### Phase 9 — `vix/hub`, the framework's own reactor

**Why now.** Phase 9 makes WS and SSE *work*, but a thread per connection is 8 MB of stack
(measured: 500 threads → +4.15 GB virtual, +34 KB RSS each) and the GC's stop-the-world gets
more expensive with every thread. V has no green threads yet (D65, R9), vlib's `net.websocket`
reactor is Linux-only and WebSocket-only, and `picoev` is an HTTP server with a parser baked in,
so the framework owns a loop. It is the only way to serve thousands of long-lived connections on
both gate operating systems.

**Depends on:** phase 8.

**Files:** `hub/{hub.v,loop_linux.c.v,loop_bsd.c.v,conn.v,timer.v,clock.v,pubsub.v}`,
tests.

- [x] **9.1 The loop substrate** (D136)
  One thread per loop, `epoll` on Linux and `kqueue` on macOS/BSD, selected at compile time by
  file name (the `picoev/loop_*` shape). Wake-up from another thread is the self-pipe trick —
  a pipe pair that both backends watch — not `eventfd` or `EVFILT_USER`, so there is one
  implementation and no per-OS wake path. Timers are a min-heap of `(deadline, conn)` and the
  `epoll_wait`/`kevent` timeout is the nearest deadline, so a heartbeat and an idle timeout cost
  no extra thread. `Hub.poll_once(timeout)` runs exactly one turn and returns how many events it
  handled; `HubOpts.now fn () i64` injects the clock, so a test drives timers without sleeping.

  **Done when:** the same test binary runs on linux and macos; a test attaches a socket pair,
  writes from the test thread and `poll_once` delivers the bytes; a timer fires on an injected
  clock without a real sleep; a `poll_once` on an empty hub returns after the timeout. — met by
  `hub/hub_test.v`, which passed on macOS arm64; Linux is covered by the CI matrix, not by this
  host.

  Delivered as `hub/hub.v`, `hub/loop_linux.c.v`, `hub/loop_bsd.c.v`, `hub/timer.v`,
  `hub/clock.v` and `hub/hub_test.v`. The backend is one file per family, selected by the file
  name: `loop_linux.c.v` is epoll and `loop_bsd.c.v` is kqueue. There is no `loop_macos.c.v`
  because V's `_bsd` suffix already includes macOS, so a separate macOS file would compile
  alongside it and define the same symbols twice; one kqueue file covers both. The self-pipe is
  an `os.pipe()` pair whose read end is registered with the backend like any connection, so a
  wake-up from another thread is one byte and the same code on both backends. `HubOpts.now` is
  the injected clock in milliseconds since the Unix epoch; `poll_once` narrows the backend
  timeout to the nearest timer and runs every due timer after the readiness pass. `run` is a loop
  over `poll_once` and calls the public `Hub.close`, because closing a descriptor another thread
  is blocked in `epoll_wait`/`kevent` on is not safe; `stop` only sets an atomic flag and writes
  the pipe, so it is idempotent and safe from another thread. Both pipe ends are non-blocking and
  `poll_once` drains to empty, and the backend fills a reused `[]Event`, so a steady turn allocates
  nothing. Descriptor registration is the private `watch`/`unwatch`/`add_timer` that 9.2 builds
  the connection state on.

  **Public API:** `hub.new`, `hub.HubOpts`, `Hub.run`, `Hub.poll_once`, `Hub.stop`, `Hub.close`.

- [x] **9.2 Connection state and backpressure** (D137)
  A connection owns a read buffer with a cap, a write queue of byte slices, a state
  (`open`/`closing`/`closed`) and a bounded amount of pending output. A read or a write is
  partial by nature: the loop reads what is there, writes what fits and re-arms the interest;
  `Client.write` from any thread appends to the queue and wakes the loop with one byte on the
  pipe. A peer whose pending output exceeds `HubOpts.max_pending_bytes`, or whose command queue
  exceeds `max_pending`, is closed rather than allowed to grow the process; a close handshake
  waits for the peer's reply, bounded by `close_timeout`. A buffer is reused from a free list
  once its connection ends, so an event in the steady state allocates nothing.

  **Done when:** a slow reader that never drains is closed at the limit; a partial write is
  completed on the next writable event; 10 000 idle connections are held with the memory of the
  buffers and nothing per connection beyond them (a new `E*` for bytes per idle connection); a
  `Client.write` from another thread is delivered; a close handshake that gets no reply is
  closed at the timeout.

  **Public API:** `hub.Client`, `Client.write`, `Client.write_string`, `Client.close`,
  `Client.id`, `Client.data`.

  Delivered as `hub/conn.v` plus the re-arm path in both backends. `hub.Conn` is the contract
  the reactor needs — `fd() int` and `close() !` — and `Client` stores it, so the hub closes
  through the adapter's shutdown-then-close instead of a raw `os.fd_close` that would leave a
  stale `net.TcpConn`. `vix.Conn` is unchanged: `fast.ConnWrap` bridges it by adding `fd()`,
  and the handler attaches a `vix.Conn` that also satisfies `hub.Conn`. `Client` owns a fixed
  read buffer, a queue of owned output slices and the connection state, and `HubOpts` gained
  `read_buffer`, `max_pending_bytes`, `max_pending` and `close_timeout`. The hub reads and
  writes the descriptor with non-blocking `recv`/`send`, because `vix.Conn.write` is all-or-error
  and a reactor needs the partial count; `add_conn` makes the descriptor non-blocking, so a peer
  that stops reading returns `EAGAIN` and the rest stays at the head of the queue. `Client.write`
  checks the limit before it copies, appends under a mutex and wakes the loop with one byte on
  the self-pipe; a `queued` flag collapses repeated wakes of one connection. The loop flushes the
  named connections, writes what the socket takes and re-arms the writable interest through the
  new `Backend.set` (epoll MOD, kqueue add-or-delete per filter). The two limits close a
  connection that would grow the process, and a close handshake shuts the writing side down and
  waits for the peer's close under a timer, so a peer that never answers is closed at the
  deadline. The read buffer comes from a bounded free list. The memory row is the `VIX_BENCH`-
  gated `hub/hub_bench_test.v` rather than a `benchmarks/` program, because `add_conn` is
  private until 9.3: 10 000 idle connections cost **8617 B** each against **4515 B** with a
  2048-byte buffer and **1032 B** with 512 (E162).

- [x] **9.3 The handler contract and pub/sub** (D137)
  The hub is byte-oriented and knows nothing about WebSocket or SSE: `Handler{on_open, on_data,
  on_close, on_tick}`, where `on_data` receives a borrowed slice valid for the call and `on_tick`
  is the per-connection timer. `Hub.attach(conn, handler)` takes ownership of a `hub.Conn` — a
  `vix.Conn` that also exposes `fd()`, which `fast.ConnWrap` does — and returns a `Client`;
  `Hub.publish(topic, bytes)` fans out to the subscribers without a thread per subscriber, and
  `Client.subscribe`/`unsubscribe` change the set from a callback or from another thread. A
  callback runs on the loop thread and must not block; the docs say so and a test enforces it
  with a timer.

  **Done when:** two clients subscribe to a topic and both receive a publish; an unsubscribe
  stops delivery; `on_tick` fires for an idle connection; a callback that panics is caught and
  closes only its connection; a publish from another thread reaches the loop.

  **Public API:** `hub.Handler`, `Hub.attach`, `Hub.publish`, `Client.subscribe`,
  `Client.unsubscribe`.

  Delivered as `hub/pubsub.v` plus the read and close paths in `hub/conn.v`. `Handler` carries
  the four optional callbacks and `tick`; `attach` creates the client, runs `on_open` before the
  descriptor is watched (so a greeting cannot race the first read), registers the watch, arms the
  tick and flushes what `on_open` queued. `on_data` receives the read buffer's slice for the
  call; each callback runs under its own recover frame, and a panic closes only that connection.
  Subscriptions are a `map[string][]u64` under `sub_lock`; `publish` copies the bytes and queues
  them under `wake_lock`, and the loop fans them out through `Client.write`, so a publish from a
  callback or another thread is one call and no subscriber owns a thread. `finish` removes the
  connection from every topic and runs `on_close` once; `Hub.close` runs `on_close` for the
  connections that are still open. `test.MemoryConn` still cannot attach: it has no descriptor
  for the loop to watch, and the tests use socket pairs. `hub/pubsub_test.v` covers the done-when:
  a publish reaches two subscribers, an unsubscribe stops delivery, `on_tick` fires on the
  injected clock, a panicking `on_data` closes only its connection, and a publish from another
  thread reaches the loop.

- [x] **9.4 Lifecycle: `App` owns the hub** (D136, D141)
  `App.hub(HubOpts)` creates the loop; `App.run` starts it before the adapter accepts and
  `App.stop` stops it in the documented order — stop accepting, drain requests, `hub.stop`
  (a close handshake bounded by `close_timeout`), wait for the loop thread — and a detached
  connection is owned by exactly one of the hub and the phase-8 registry, never both. A process
  that never calls `App.hub` compiles and runs the phase-8 runtime unchanged, so the hub is an
  opt-in deployment shape, not a second mandatory subsystem.

  **Done when:** `App.stop` closes a hub connection and returns within the bound; a hub that was
  never started costs one branch; `App.run` with the hub is covered by a socket test on both
  operating systems.

  **Public API:** `App.hub`.

  Delivered as `App.hub` and the `run`/`stop` wiring in `app.v`, the platform glue in
  `app_hub_bsd.v`/`app_hub_linux.v`, plus `Hub.run`'s close handshake in `hub/hub.v`.
  `App.hub` creates the loop once and returns it, so a handler can attach; a second call
  returns the same loop and the first options win. `App.run` spawns `hub.run()` before
  the adapter and sets an atomic `hub_running`; the thread clears it when `run` returns. `settle`
  closes the detached set, then stops the hub and waits for the loop thread inside the shared
  `shutdown_timeout`, then drains the requests and waits for the detached handlers; a loop created
  but never run is closed directly. On `stop`, `Hub.run` calls `Client.close` on every connection
  and polls until `conns` is empty or `close_timeout` passes, then `close`. Ownership is by
  construction: `Ctx.detach` does not register, `rt.serve` registers in the phase-8 set and
  `hub.attach` registers in the hub. The socket test in `adapter/fast` detaches a connection,
  attaches it to the hub, reads a publish through the loop and asserts `stop` closes it and returns
  inside the bound; the rest of the suite is the process without `App.hub`. The order differs from
  the plan text in one place: the hub is closed next to the detached set, before the request drain,
  because both unblock a handler; the whole wait is still inside one `shutdown_timeout`.

- [x] **9.5 The soak and the numbers** (D136)
  10 000 idle connections and a fixed publish rate for a minute: RSS, p99 of the publish latency,
  events per second and the loop's CPU. The hub is the one place where a regression is invisible
  in a request benchmark, so the soak is the gate and its numbers are `E*` entries.

  **Done when:** the soak holds 10 000 connections without unbounded RSS growth, and its three
  numbers are in `SPECIFICATION.md`.

  Delivered as `benchmarks/hub_soak.v`: `--connections`, `--seconds` and `--rate` shape the run,
  the server ends subscribe to one topic and the peer ends go to a second hub whose handler counts
  the bytes it reads, so the delivery rate is measured on the far end. Both loops run on their own
  thread and record their own thread CPU time, and the publisher runs on the main thread, so the
  CPU rows are the loops' and not the process's. The resident set is sampled twice a second with
  `proc_pidinfo`/`/proc`, because a spawn cannot sample a process holding twenty thousand
  descriptors. The gate is the second half of the run: the first half pays for the allocator's
  arena, and a hub that kept its queues would still be climbing in the second, which grew by
  nothing. The arena needs about two and a half minutes to stop growing, so the gate needs a
  five-minute run and a one-minute run reports the resident set without gating it — a flat second
  half in a one-minute run was a slice of the ramp, not a plateau. The subscriber side is stopped
  first, so it sends the first FIN and the peer sockets skip TIME_WAIT — otherwise a second run
  cannot dial. The soak raises its own soft descriptor limit, because ten thousand connections
  are twenty thousand descriptors and a default shell allows 256; below that the dial or the
  accept fails with an `EMFILE` that names no cause. A warmup phase runs before the measured one
  for the same reason. The measured row is E163: every event delivered, p99 235 us, 20 000
  events/s, 66 % of one core, and 5 034 B per connection over both ends.

  **Public API:** none.

**Gate**

```
v test .                          # linux and macos in CI
v -prod run benchmarks/hub_soak.v -- --seconds 60
```

**Size:** 9.1 ~350 lines + tests, 9.2 ~300 lines + tests, 9.3 ~200 lines + tests,
9.4 ~80 lines + tests, 9.5 ~120 lines + benchmark.

### Phase 10 — Protocols on the hub

**Why now.** The hub is bytes; WebSocket and SSE are protocols. Both are thin layers on 9.3,
and both are what the milestone exists for.

**Depends on:** phase 9.

**Files:** `plugin/ws/` and `plugin/sse/` (new submodules), `sse.v`, `hub/`, examples, tests.

- [x] **10.1 `plugin/ws`** (D143)
  The handshake is the plugin's: validate `Upgrade`/`Connection`/`Sec-WebSocket-Version`, compute
  `Sec-WebSocket-Accept`, pick a subprotocol, check `Origin` when the route asks, write the `101`
  through the `Conn` of a full hijack (D133), then attach the connection to the hub. Framing is
  the plugin's too: reuse `net.websocket.ServerFrameDecoder` if the compile cost of the import is
  acceptable (measured, not assumed), otherwise the ~150-line decoder the format needs.
  `WsHandler{on_open, on_message, on_close, max_message, idle_timeout, protocols, check_origin}`
  is the shape viltrum proved; `on_message` receives a whole message, fragments joined, text
  checked to be UTF-8; a message over `max_message` closes with 1009; a ping is answered in the
  loop, not by the app.

  **Done when:** a socket test completes the handshake with a browser-shaped request, round-trips
  text and binary, reassembles a fragmented message, answers ping with pong, closes with a code,
  refuses a bad key with 400 and a bad version with 426, and a client that sends 10 000 messages
  gets them all without unbounded memory.

  Delivered as `plugin/ws/ws.v` and `plugin/ws/frame.v`: `new(loop, handler)` returns a
  `vix.Handler` that validates the upgrade request, writes the `101` and attaches the detached
  connection to the hub. The connection is taken with `Ctx.detach()` and not `takeover`, because
  the hub owns it after the handler returns and `takeover` would tell the adapter to close it
  (D134). The `101` is written before the `if conn is hub.Conn` narrows the interface, because the
  narrowed value is `hub.Conn` and carries no `write`. The decoder and the encoder are the plugin's
  own: importing `net.websocket` costs 43 s of `-prod` build and 275 KB of binary for a decoder that
  needs no socket I/O (E166). `frame.v` decodes masked client frames without I/O, joins fragments,
  checks UTF-8 per fragment, enforces the canonical length encoding and the control-frame limits,
  and fails with the close code the plugin sends (1002, 1007, 1009). `ws.v` answers a ping with a
  pong, echoes a close, and closes an idle connection through `hub.Handler.tick`. Per-connection
  state is a `Ws` captured by the `on_open`/`on_data`/`on_close`/`on_tick` closures and reachable
  from the callbacks, so `Client.data` is not used and the user's `on_open` runs before the
  descriptor is watched. `examples/ws` is the browser-shaped client and builds with `-prod`.

  Review hardened the surface (D145): `WsRequest` exposes the handshake request and the negotiated
  subprotocol, so an app can authenticate from a query string or a cookie; `close_code` and
  `close_reason` are set before `on_close`; `Ws.close` rejects an invalid code and cuts the reason
  to the 123 bytes a control frame leaves; a peer close without a code is echoed without one; an
  outgoing frame over the hub's `pending_limit` is an error and not a dead connection;
  `idle_timeout` counts both directions and the read tail is reused in place. The attach is
  posted to the loop (D144): the request worker is not the loop, and a timer armed from it was
  never reached (E167).
  The hub gained `on_shutdown` (a `1001` on stop), `write_owned` (one copy per frame) and
  `pending_limit`.

  **Public API:** `ws.new`, `ws.WsHandler`, `ws.Ws`, `ws.WsMessage`, `ws.WsRequest`.

- [x] **10.2 SSE on the hub** (D138, D147)
  `sse.attach(hub, conn, opts)` writes the head of 8.5, registers the connection, and encodes
  each event with `SSEEvent.encode_into` (D132) into a `Client.write`; a heartbeat comment goes
  out on `opts.heartbeat` when nothing else has, so a proxy does not drop an idle stream. A
  publish to a topic reaches every subscriber, so a broadcast is one call from any thread. The
  inline `Response.sse`/`sse_events` stay for the simple blocking case, and the docs say which
  one holds a worker.

  **Done when:** a hub stream delivers three events, sends a heartbeat on an injected clock,
  stops on the client's disconnect, and serves 1 000 subscribers from one publish with a
  bounded p99 (a new `E*`).

  **Public API:** `sse.attach`, `sse.Opts`, `sse.Stream`.

  Delivered as `plugin/sse` (D147): `module sse`, `import vix.plugin.sse`, the counterpart of
  `plugin/ws`. The task's *Files* line named the root `sse.v` while its *Public API* named a
  `sse` package; the package wins, because D9 puts a user-facing package under `plugin/` and
  `ws` set the precedent, and the root `sse.v` keeps the encoder and the inline path. `attach`
  takes a `vix.Conn` (it writes the head, so it needs `write`), refuses one that is not also a
  `hub.Conn`, and posts the registration to the loop (D144). The stream holds the bytes a
  handler wrote before the loop ran, so `attach` followed by `send` needs no ordering rule; the
  encoder is reached through an `io.Writer` over `Client.write`, so there is no second `data:`
  writer. The heartbeat is a tick that follows a period with no other output, which is what an
  injected clock can drive. `sse_test.v` covers the head, three events, the pre-attach queue,
  the heartbeat on an injected clock, a publish to a subscribed stream, `retry`, the disconnect,
  two threads sending into one stream, the four refusals (each one also closes the connection,
  because a detached one has no other owner) and a route that detaches through the adapter;
  `examples/sse` serves a browser page and publishes from a second route. The
  1 000-subscriber row is `benchmarks/sse.v` and the numbers are E168.

- [x] **10.3 Custom protocols and the documentation** (D138)
  An example (a line-based echo and a small binary protocol) uses `Hub.attach` directly, so the
  byte-level contract is exercised by something other than WS and SSE. `README.md` gains the
  table of the three runtimes — inline `Stream` (holds a worker), `rt.serve` (a thread per
  connection), `hub` (one loop) — with the numbers that choose between them.

  **Done when:** both examples build with `-prod` and are covered by a test; the README table
  cites the measured `E*` rows.

  Delivered as `examples/echo` and `examples/binary`, two protocols on `Hub.attach` with no
  plugin: a line protocol (`PING`/`ECHO`/`QUIT`) and a length-prefixed binary one (big-endian
  `u32` length, then an opcode: `0x01` echo, `0x02` ping). Both take the connection with
  `Ctx.detach()`, write their own `101` through it and post the attach to the loop (D144); the
  per-connection state is a decoder the callbacks capture, and each closes the connection past
  its own limit (`max_line`, `max_frame`), because the hub bounds the queued output and not the
  bytes a protocol reassembles (D137). Each example splits `build` from `main` and ships a
  `main_test.v` that serves the real routes on a free port and speaks the protocol over a
  socket — the hub owns a descriptor, so the in-process client cannot reach it — covering a
  command and a frame split across two writes, a message over the limit, and a close asserted as
  `io.Eof`, so a read timeout cannot pass for one. `README.md` gained *Long-lived connections*:
  the table of the three runtimes with their costs (inline `Stream` holds a worker, D85;
  `rt.serve` one thread and about 36 KB per connection, E161; the hub about 4.5 KB per idle
  connection, E162) and the hub's delivery numbers (E163, E168), and the stale "until a
  connection takeover lands" limitation is gone, because the table answers it.

  **Public API:** none.

**Gate**

```
v test .                          # linux and macos in CI
v -prod build examples/ws
v -prod build examples/sse
v -prod run benchmarks/hub_soak.v -- --seconds 60
```

**Size:** 10.1 ~350 lines + tests, 10.2 ~120 lines + tests, 10.3 ~120 lines + examples.

---

## Milestone M7 — Ergonomics (phases 14–18, 20)

*Runs before v0.1.0: every phase here but 20 adds public surface, and phase 11 freezes it.*

**Why.** The core, the adapter, the runtimes and the protocols are done, but a Phoenix-shaped
application is still assembled by hand: there is no route listing, no session or CSRF, no
configuration convention, no bounded place to run blocking work, no chat-shaped example of the
hub and the dev error page is a status and a message. None of these is a transport problem; all of
them are what an application feels like to build.

**Numbering.** The phase numbers are chronological by addition, not by execution. The order is
1–10, 14–18, 20, then 11–13.

**Gate**

```
v test .
v check-md .
v -prod build examples/...   # the example each phase adds
```

### Phase 14 — Route table

**Depends on:** phase 2 (the route list and the name index).

**Files:** `route.v`, `router.v`, `app.v`, tests, `README.md`.

- [x] **14.1 The table** (D158)
  `RouteInfo{method, path, name, has_params}` with `str()`, `Router.route_table()`,
  `App.route_table()`, and a private `method` field on `RouteEntry`, because the method lived
  only in the trie key. The listing itself is a project-side `routes.vsh`, not a framework
  binary: a tool shipped by `vix` cannot import the application that owns the routes.

  **Done when:** the table reports method, pattern, name and `has_params` for a top-level route,
  a group route (prefix baked in) and an anonymous route; `str()` pads the method; a stale
  `Router` copy reports the routes it has.

  **Public API:** `RouteInfo`, `RouteInfo.str`, `Router.route_table`, `App.route_table`.

### Phase 15 — Dev error page

**Depends on:** phase 14 (the 404 hint reads the route table).

**Files:** `error.v`, `error_dev.v` (new), tests, `README.md`.

- [x] **15.1 The page** (D159)
  In `dev` only, the rendered error page carries the request id, the method, the target and the
  matched route pattern, and for a 404 the three closest registered patterns by edit distance.
  No request headers: `cookie` and `authorization` would land on a page. A stack trace is not
  available — `recover()` returns only the message and the frames are already unwound — so the
  page says so instead of pretending.

  **Done when:** a dev 500 page names the route and the request id, a prod page keeps the status
  and the code only, a 404 suggests a near pattern, and a page built from a message with HTML in
  it is escaped. — met by `error_test.v`.

  Delivered as `error_dev.v` plus the `RenderOpts.req` field and the `render_error` call that
  fills it: `DevRequest{method, target, path, route, request_id, routes}` is the zero value
  outside dev, so the production path reads no route table and pays one comparison. The id is
  read from the response header `X-Request-Id`, the name the bundled middleware writes, because
  a generated id exists only in the response. Suggestions compare the request path with the
  pattern's shape segment by segment, so a placeholder costs nothing: with a whole-string
  distance, `/userz/42` against `/users/{id}` spent its budget on the concrete `42` and was never
  suggested. The row is not added to the response header list, because the page lists no headers
  at all. `render_html` lost its message parameter: it is now the production page, and the dev
  page replaced the branch that used it.

  **Public API:** none.

### Phase 16 — Session, CSRF and auth

**Depends on:** phase 4 (the cookie API and the test client's cookie jar).

**Files:** `middleware/session/`, `middleware/csrf/`, `examples/auth/`, tests.

- [x] **16.1 Session** (D160)
  A `Store` interface and a signed-cookie store as the default: HMAC-SHA256, base64url, a `ttl`,
  `rotate()` against fixation. The session lives in the request state (`Request.set`), never in a
  new `Ctx` field, and is reached through `session.current(c)`.

  **Done when:** a test client logs in and keeps the session across requests, a rotated session
  invalidates the old value, a forged cookie and an expired one both start a new session, a
  handler that changes nothing writes no cookie, and a route without the middleware fails with a
  message that names the state key. — met by `middleware/session/session_test.v`.

  Delivered as `middleware/session/{session.v,store.v}`. The cookie value is
  `v1.<payload>.<signature>`, both parts base64url, and the version prefix is inside the signed
  text. The payload is JSON of `{iat, data}`, so the expiry is checked without a second field in
  the cookie. `Store` methods take `&self` and `MemoryStore` keeps its map, its lock and its
  counter behind a `&MemoryState`: the middleware captures one store value and calls it from every
  request thread, so a `mut` capture would be a shared value the compiler cannot protect. The
  cookie is written after a successful handler and only when the data changed, so a visitor who
  never logs in carries none; the price is that a session that changes during a failed request is
  not saved.
  `Opts.secure` defaults to `true`, because the opposite default is a session cookie on plain HTTP.
  The cookie store refuses a value over 4096 bytes, the size a browser accepts, so a session that
  grew too large fails with a 500 that names the size instead of a cookie the client drops
  silently. Hardened in D166: `MemoryStore` ids are random rather than clock-derived, a rotation
  deletes the id the request carried, expired entries are swept, `previous_secrets` lets a secret
  rotate without logging everyone out, and a session-dependent response carries `Vary: Cookie`.
- [x] **16.2 CSRF** (D161)
  A token bound to the session, checked on every unsafe method from `X-CSRF-Token` or the
  `_csrf_token` form field, answered as a 403 `csrf`. A missing session middleware is a clear
  500, not a silent pass.

  **Done when:** a GET hands out a token and a session, a POST with that token in the header or
  in the form field passes, a POST without one and a POST with another session's token are 403,
  a safe method needs no token, and a chain without `session.new` names it. — met by
  `middleware/csrf/csrf_test.v`.

  Delivered as `middleware/csrf/csrf.v`. The token is 16 random bytes in base64url, stored in the
  session under `vix.csrf` and compared with `crypto.subtle.constant_time_compare`. The header is
  read first, so an XHR needs no body; a form body is parsed only when its content type says it is
  one, and the parse is cached on the request, so the handler that reads the same form pays once.
  A body that is not a form is never read, which keeps the body-once contract intact for a JSON
  handler. `token` returns `''` without the session middleware so a renderer cannot fail on a
  broken chain, while the middleware itself answers a 500 that names `session.new`. `csrf.rotate(c)`
  was added in D166 and `auth.login` calls it, so a token handed out before a login does not
  survive it.
- [x] **16.3 Auth** (D162)
  Not a generator and not a user table: `auth.login`, `auth.user[T]`, `auth.require[T]` over the
  session, plus an example that shows the pattern end to end.

  **Done when:** a client logs in and reaches a guarded route, a guarded route is a 401 before a
  login, a logout drops both, a stale id leaves the request anonymous, and the example builds
  with `-prod` and is covered by a test. — met by `middleware/auth/auth_test.v` and
  `examples/auth/main_test.v`.

  Delivered as `middleware/auth/auth.v` and `examples/auth`, which installs the three phases in
  order — session, csrf, auth — and drives the whole flow: a form with the token, a POST that
  checks the password, a guarded dashboard and a logout that rotates. The loader takes the id and
  not the context, so the example captures its state the way an application captures a database
  handle. Two facts were confirmed by compiling and are recorded in `AGENTS.md`: a closure inside a
  generic function must list the type parameter — `fn [captures] [T] (...)` — and a generic call
  from that closure works, which is what lets `auth.new[T]` store `&T` in the request state.

  **Done when:** a test client logs in and keeps the session across requests; a rotated session
  invalidates the old cookie; an unsafe request without the token is a 403 and with it passes; a
  request with no session middleware fails with a message that names the middleware.

  **Public API:** `session.Store`, `session.CookieStore`, `session.MemoryStore`,
  `session.current`, `session.middleware`, `csrf.middleware`, `csrf.token`, `auth.login`,
  `auth.current`, `auth.require`, `auth.middleware`.

### Phase 17 — Configuration convention

**Depends on:** nothing (documentation and one example).

**Files:** `examples/config/`, `README.md`, `SPECIFICATION.md`.

- [x] **17.1 The convention** (D163)
  One function per application, `fn config() !vix.Options`, called from `main`, with the
  environment read through `Options.from_env` and the required secrets through `os.getenv` plus an
  explicit failure. No config file, no loader, no `Config` type: `Options` is what the framework
  reads and the rest is the application's.

  **Done when:** the example builds with `-prod`, boots with no environment (defaults), and
  fails with a message that names the missing variable when a secret is absent. — met by
  `examples/config/main_test.v`.

  Delivered as `examples/config/main.v`. The function takes no argument: the run mode is a field
  of `Options`, so `Options.from_env()` resolves it and `config` reads it back, which removes the
  circular `config(env)` signature this plan sketched. The example also shows the run mode driving
  a security default — `secure: env == .prod` on the session cookie — and a `required(name)`
  helper that fails with the variable's name instead of a fallback secret in the code.

  **Public API:** none.

### Phase 18 — Worker pool

**Depends on:** phase 9 (the loop and the `stop` order it defines).

**Files:** `pool/{pool.v,pool_test.v}`, `app.v`, `benchmarks/`, tests.

- [x] **18.1 The pool** (D146)
  `pool.new(PoolOpts) !&Pool`, `submit(fn () !) !`, `close()`, a per-job recover frame, a bounded
  queue and the 4096-worker ceiling.

  **Done when:** a full queue returns an error instead of hanging, a panicking job does not stop
  the pool, and a queued job is drained by `close`. — met by `pool/pool_test.v` (13 tests, eight
  consecutive runs green).

  Delivered as `pool/pool.v`. The queue is a `chan Job` of capacity `queue` and `submit` uses
  `try_push`, so a full queue is an error and never a wait. `queue` must be at least 1: with an
  unbuffered channel `try_push` fails whenever a worker happens not to be receiving at that
  instant, which made the first version flaky under test. `workers: 0` resolves to
  `runtime.nr_cpus()` and anything over 4096 is refused. A worker that panics or returns an error
  logs it and takes the next job.
- [x] **18.2 The application owns it**
  `App.pool(opts) !&pool.Pool`, closed by `App.stop` after the hub under the same
  `shutdown_timeout`, with a stuck job reported instead of waited for.

  **Done when:** `stop` closes the pool and a submit afterwards is an error, and a second
  `App.pool` is refused. — met by the two pool tests in `app_test.v`.

  Delivered in `app.v`. The pool is closed at the end of `settle`, after the requests have drained
  and the detached handlers have returned, so a job submitted by an in-flight handler still runs
  and still gets the rest of the deadline. The wait is bounded by `Pool.close_until(deadline)`, a
  second public method next to `close()` with one named consumer — `App.stop` — because D146
  asks the application to bound the wait and a single `close()` cannot both join and be bounded. The
  private scratch pool of phase 5 was renamed from `pool` to `scratch_pool` so the new public
  method could take the name the plan gives it; the rename is private and `Ctx.scratch[T]` is
  unchanged. `benchmarks/ctx.v` and `benchmarks/middleware.v` were re-run after the change and
  moved by nothing (middleware: 9 ns/op for three layers, unchanged).
- [x] **18.3 The numbers**
  A hub benchmark with a 50 ms blocking job per message keeps the loop's p99 unchanged; the row
  is an `E*` entry.

  **Done when:** a full queue returns an error instead of hanging; a panicking job does not stop
  the pool; `stop` drains within the deadline; the loop's p99 does not move. — met by
  `benchmarks/pool_loop.v`, recorded as E171.

  Delivered as `benchmarks/pool_loop.v` and added to `bench_programs`, so `v make.vsh bench` runs
  it. Three modes — idle, inline `time.sleep(50ms)`, and the same sleep submitted to an 8-worker
  pool — over one 2 s window with 40 messages every 10 ms; a second hub connection with a 1 ms
  tick reports the loop's own turn. Idle p99 1809 µs, inline p99 852050 µs, pooled p99 2876 µs;
  five repeats kept the pooled row inside the idle row's spread. The benchmark gates on the claim:
  the inline mode has to show the block, and the pooled mode has to stay within 5 ms of idle and
  an order of magnitude below inline.

  **Public API:** `pool.Pool`, `pool.PoolOpts`, `pool.new`, `Pool.submit`, `Pool.close`,
  `App.pool`.

- [ ] **18.4 The queue depth** — *deferred indefinitely, no date*
  `Pool.pending() int` — the jobs waiting plus the jobs running, so a caller can answer "shed or
  wait" before `submit` refuses the work.

  **Done when:** the number is a snapshot that does not take the worker lock, and a test shows it
  at zero on an idle pool, at the queued count while a worker is blocked, and back to zero after
  `close`.

  **Public API:** `Pool.pending`.

  Not in 0.1 because nothing in the framework reads it: `submit` already answers the only question
  the hot path asks. The addition waits for its consumer — a health endpoint or an adaptive
  shedder — so that the field it needs is the field it gets.

  Deferred indefinitely by the author, and the task is not next in line. Two reasons beyond the
  missing consumer. `submit` never waits, so "shed or wait" has no wait branch: the caller either
  submits or does not, and `submit` already reports a full queue. And the sum is the wrong number
  for the decision it is meant to serve — 8 running with an empty queue and 0 running with 8
  queued both read as 8, while the first is throughput and the second is a stall; a shedder needs
  the waiting count, a capacity probe needs the running one. A future task therefore revises the
  shape (`waiting()` or `stats() (waiting, running)`) before it adds a field, and it starts by
  naming its consumer.


### Phase 19 — Jobs

**Status: out of v0.1.0.** A job queue with retries, scheduling and a durable store is a separate
library, not a web framework: the store is a database `vix` does not have, and everything 19.2
asks for — `attempts`, a backoff, `scheduled_at`, a uniqueness key — is a queue's domain and not
a transport's. What the framework owes an application here is the executor, and `pool` (D146) is
it: `App.pool` plus `pool.submit(fn () !)` already queue background work from a handler. 19.3
asked a restart to survive a *stubbed* durable store, which is the same contradiction in one
sentence — the part that survives a restart is the part the framework would not own. The three
tasks below are kept as the record of the plan, not as work; the shape moves to `v0.2 backlog`
as a library over `vix.pool`. The estimate was ~400 lines.

**Depends on:** phase 18 (the pool is the executor).

**Files:** `plugin/jobs/`, `examples/jobs/`, tests.

- [ ] **19.1 Queue and store** (D164)
  `jobs.new(pool, opts)` with a `Store` interface: enqueue, take, complete, retry, and a
  `MemoryStore` as the default. Persistence needs a database the framework does not have, so a
  durable store is an interface a project fills.
- [ ] **19.2 Retries and scheduling**
  `attempts`, an exponential backoff, a `scheduled_at` for a delayed job, and a uniqueness key so
  a repeated enqueue is one job.
- [ ] **19.3 The example**
  An example that enqueues, retries a failing job and survives a restart with the durable store
  stubbed out.

  **Done when:** a failing job is retried `attempts` times with a growing delay and then dead; a
  job scheduled in the future runs after the delay on an injected clock; a duplicate key is one
  job; `stop` drains the queue.

  **Public API:** `jobs.Job`, `jobs.Opts`, `jobs.Store`, `jobs.MemoryStore`, `jobs.new`,
  `Queue.enqueue`, `Queue.close`.

### Phase 20 — Chat example

**Depends on:** phase 10 (`plugin/ws`).

**Files:** `plugin/ws/`, `examples/chat/`, tests.

**Status: the channel and presence packages are out, the example stays.** A channel is a topic
plus `on_join`/`on_message`/`on_leave` and a fixed envelope, and presence is a refcount — both are
an application protocol on top of a transport the framework already ships (`plugin/ws` for the
framing, `hub` for the connections). Shipping them would freeze a wire format in 0.1.0 that
the framework does not own: the envelope's `ref` is only meaningful together with a client, and
`vix` ships none. What the framework cannot hand an application, and what the example shows, is the
join/leave lifecycle: a socket that drops without a `leave` still has to go offline, and that is one
callback plus a registry. The shape moves to `v0.2 backlog` as a library over `vix.plugin.ws` and
`vix.hub`.

- [x] **20.1 The chat example**
  `examples/chat` on `ws` alone: a client joins `/chat/{room}` with
  `{"event":"join","nick":"alice"}`, a `msg` reaches every member of the room, presence is the
  application's own registry, and an unknown room is refused with an application close code.

  **Done when:** two clients join a room and both receive a broadcast; a member is reported
  offline on a socket close that sends no leave; an unknown room is closed with a code; the
  example builds with `-prod` and is covered by a test. — met by `examples/chat/main_test.v`.

  Delivered as `ws.broadcast` in `plugin/ws` and `examples/chat`. The example owns what the
  framework refuses to own: the envelope (two flat structs, `InEvent` and `OutEvent`), the room
  allowlist, and a `Rooms` registry that maps a connection id to `{room, nick}` under a mutex. The
  room comes from the path, so the `WsHandler` is built inside the route handler and not at
  registration, and a refusal happens in `on_open` — a browser's WebSocket API cannot see an HTTP
  status, so a 404 before the upgrade looks like a network failure and the close code is the only
  way to say why.

  A broadcast goes through `ws.broadcast` (D167) and not through `Hub.publish`: a publish reaches
  a subscriber's queue without passing the plugin, so a subscriber would receive a payload and not
  a message. The helper frames once and publishes, which keeps the framing in the plugin and makes
  the call safe from any thread, so a route handler can broadcast as well as a callback. The first
  version of the example stored `&ws.Ws` per member and wrote to each connection instead: it
  needed `@[heap]` on `Ws` for the handle to be storable, built one frame per member, and was
  correct only on the loop thread. The example's own socket test caught the payload-without-a-frame
  bug that started this, and the helper is the fix that makes it impossible rather than documented.

  The test speaks WebSocket over a socket, because the hub owns a descriptor and the in-process
  client cannot reach it: a masked client frame out, an unmasked server frame in, and the handshake
  is verified down to `Sec-WebSocket-Accept`, so a 101 that arrives for the wrong reason fails.

  **Public API:** `ws.broadcast`.

**Size:** 14.1 ~150 lines, 15.1 ~150, 16.1–16.3 ~450, 17.1 ~60, 18.1–18.3 ~350,
20.1 ~200 lines + example.

---

## Release

### Phase 11 — Release 0.1.0

**Why now.** Freezing the API is a one-way door; it happens after the whole surface exists —
including the long-lived-connection surface M5 adds — and has been exercised by examples.

- [x] **11.1 API review**
  Every `pub` symbol in the root module and its submodules is intentional, documented and
  covered by a test. Remove what leaked from the implementation (D5).

  **Done when:** every `pub` symbol in the root module and its submodules has a doc comment
  that starts with its name and is reached by a test, directly or through the consumer the
  test drives, and a symbol without a named consumer is gone. — met by an audit of all 352
  `pub` declarations in the root module and its nine submodules, each checked for a doc
  comment, a reference from a `*_test.v`, a consumer in the source, `README.md`,
  `SPECIFICATION.md` and the examples. No symbol was removed: every one has a named consumer
  or is public by decision. `TestResponse.header_values_custom` and
  `TestResponse.has_header_custom` are the two the audit flagged as consumerless — the first
  is called only by `header_values`, the second only by a test — and the author kept both as
  test-client accessors a user needs, so the review's job there was to cover them rather than
  drop them. `vix.safe_return_to` was the only public symbol with no test at all: it has no
  consumer in the tree because D153 makes it the handler-facing name of `url.local_path`, so
  `url_test.v` now tests the guard through the re-export. The enum form of
  `Response.keep_header` was covered only through `keep_header_custom`, so `response_test.v`
  now commits a header by name. The two doc comments that start with a receiver-qualified
  name, `CookieStore.new` and `MemoryStore.new`, stay: `store.v` is the only file with two
  `new` constructors, and the prefix is what tells them apart in `v doc`. The review's
  outcome is the two new test files and the two added assertions, not a smaller API.

- [ ] **11.2 Changelog and spec**
  Full 0.1.0 entry; append every `E*` measured during the build; close R1–R8 with the final
  state.

- [ ] **11.3 Tag and publish**
  `git tag -a v0.1.0`, publish to VPM.

---

## Milestone M6 — Own transport (phases 12–13)

*After v0.1.0. The release ships on `fasthttp`; M6 replaces it with a server the project owns,
and the two are compared on the same host before the old one is dropped.*

**Why.** `fasthttp` is the floor vix sits on: 0.226 µs/req bare against 0.340 for `vix_gc`
(E121), and it is a C library with its own reactor, its own limitations (E111 thread-sanitizer
warnings, no `101`) and no path to the hub of phase 9. A transport of our own is the only way to
own the last 0.11 µs, to run keep-alive, pipelining and takeover on one loop, and to make the
adapter boundary carry a second implementation instead of a promise (D2, D74).

**Shape.** The transport is an adapter like any other: it imports `vix`, implements `Server` and
calls `App.serve_into`; this milestone adds no core API, and a need that the core cannot meet is
a decision before it is code. It reuses the loop substrate of phase 9 and the kit of phase 12.

### Phase 12 — Adapter kit

**Why now.** The serializer (43 ns, E112), the arena lifecycle (D87) and the per-worker buffers
are private to `adapter/fast`; a second adapter would copy ~600 lines and drift. Moving them is
behaviour-neutral and is the precondition for phase 13.

**Depends on:** phase 11 (the release freezes the core; the kit moves code, it does not change
it). 12.1 ran before the freeze by the author's decision: the move is behaviour-neutral, and the
surface it moves is smaller than the review 11.1 does.

**Files:** `adapter/kit/{write.v,arena.v,worker.v}` (new), `adapter/fast/*`,
`benchmarks/{e2e.v,wire/wire.v}`.

- [x] **12.1 Move the serializer and the arena helpers** (D152)
  `head_size`, `put_head`, `write_response` and `arena_begin`/`arena_leave`/`arena_free_after`/
  `arena_end` move to `adapter/kit` as an exported API; `adapter/fast` keeps its `fasthttp` glue
  and calls the kit. No behaviour change: the byte-level tests move with the code.

  **Done when:** `v test .` is green, `benchmarks/e2e.v` lands within 2% of the pre-move row,
  and `adapter/fast/write.v` is glue only. — met by `adapter/kit/write_test.v`,
  `adapter/kit/arena_test.v` and `adapter/fast/fast_test.v`. The serializer benchmark is
  **26 ns/op** before and after the move, which is the row that measures this code; `e2e`
  cannot resolve 2% on this host, where one row moves by 10–23% between two runs of the same
  binary (pre-move `hello` 87.3 and 79.4 µs, post-move 80.5 and 83.3 µs), and the serializer is
  0.03% of that row.

  Delivered as `adapter/kit/write.v`, `adapter/kit/arena.v` and their tests. `write.v` holds
  `Head`, `write_response`, `write_head`, `head_size` and `put_head` with the primitives they
  need (`put_bytes`, `put_decimal`, `decimal_len`, `bodyless`, `is_head`, `status_line`,
  `reason`), plus `resolve_content_type`/`has_header`, which are the `Content-Type` policy the
  file and stream writers ask the serializer for. `arena.v` holds the four scope calls behind
  `$if prealloc`, so the default build still compiles them to nothing. `adapter/fast/write.v`
  keeps the `fasthttp` writers — the deferred file, the range resolver, the chunked stream and
  its `net.TcpConn` wrapper — and calls `kit.` for every head; `stable_path` stays in `fast.v`,
  because it copies into the worker buffer that 12.2 moves. The bench moved with the symbol:
  `adapter/fast/write_bench_test.v` is now `adapter/kit/write_bench_test.v`, and `make.vsh`
  follows it. `adapter/fast/fast_test.v` lost the eleven serializer tests and the two helpers
  they used; the two arena tests were split — the scope test moved to the kit, the `stable_path`
  one stayed with the adapter it still belongs to. The kit gained three tests the adapter never
  had: `head_size` and `put_head` are written without a bounds check, so a table test sizes every
  shape of head and writes it into a buffer of exactly that size (verified by breaking
  `head_size` on purpose); and `has_header`/`resolve_content_type` became public, so the block
  scan and the `Content-Type` policy they encode are pinned by a table now.

- [x] **12.2 The worker-buffer contract** (D139, D157)
  The kit owns the per-worker scratch: the header block handed to `Ctx.resp.headers`, the
  pre-seeded `req` slices of 7b.3, and `stable_path`. A second adapter gets the `-prealloc`
  lifecycle from one struct instead of re-deriving it. This supersedes the proposal to put the
  arena helpers in the core: a shared adapter package is smaller than a core API and does not
  need a `$if prealloc` branch in `Ctx`.

  **Done when:** a test adapter built on the kit serves one request in a unit test, and a
  `-prealloc` build of `adapter/fast` still passes.

  Delivered as `adapter/kit/worker.v`: `Worker` holds the response header block, the three
  request slices of D139 and the file-path buffer, and exposes `new_worker`, `seed`, `store` and
  `stable_path`. `adapter/fast` keeps only `RawRequest` and the connection wrapper on its
  `Worker` and nests the kit struct, so `stable_path` left `fast.v` and the `-prealloc` branches
  are in one place. The move is behaviour-neutral in a default build. Under `-prealloc` `seed`
  and `store` now compile to nothing, which fixes a pre-existing bug: the adapter seeded and
  stored the header block in both builds, so a handler that appended a header left the worker
  pointing into the freed request arena, and the next request appended into that memory.

  **Done when:** met by `adapter/kit/worker_test.v`, which serves a request end to end through
  `new_worker`/`seed`/`store`/`write_response` and checks that the second request reuses the
  same arrays, and by `adapter/kit/worker_prealloc_test.v`, which took the `stable_path` test
  from the adapter and can run on every platform because the buffer no longer belongs to the
  Linux-only file, and which pins the header-block fix by asserting that a block grown in the
  arena is not stored on the worker. That test fails when the two guards are removed.

  `v -prealloc -o /tmp/vix_e2e benchmarks/e2e.v` compiles `adapter/fast`; it cannot run there,
  because the kqueue backend refuses `-prealloc` (R10), so the Linux gate line below still
  applies.

**Gate**

```
v test .
env VIX_BENCH=1 v -prod test .
v -prod run benchmarks/e2e.v
# -prealloc is refused on the kqueue backend (R10), so this line is Linux-only
env VIX_BENCH=1 v -prealloc -prod test adapter/fast
```

**Size:** ~150 lines moved + tests.

### Phase 13 — Own HTTP/1.1 transport

**Why now.** The kit makes the writer and the buffers shared; the parser and the connection loop
are the two pieces fasthttp still owns.

**Depends on:** phase 12 (the kit) and phase 9 (the loop substrate and the takeover contract).

**Files:** `adapter/own/{own.v,parse.v,serve.v,worker.v}` (new), `benchmarks/`, `examples/`.

- [ ] **13.1 The parser writes into `RawRequest`** (D142)
  A hand-written HTTP/1.1 request parser fills `method`, `path`, `query`, the raw header block
  and the body source as subslices of the read buffer: no `net.http.parse_request` (E42: ~2 µs),
  no intermediate struct. A chunked body is decoded in place, as `map_request` does (E110).
  Every slice is bounds-checked first; a malformed request is a 400 on the connection, never a
  panic.

  **Done when:** a table test covers the request line, 40 headers, `Content-Length`, a chunked
  body, two pipelined requests and five malformed shapes; the parser costs under 100 ns on a
  500 B request, recorded as an `E*`.

- [ ] **13.2 The connection loop** (D142)
  One `accept` loop and `Options.workers` threads, each with the phase-9 loop and its own
  read/write buffers: keep-alive, pipelining, `Connection: close`, idle and header timeouts. A
  response goes through the kit serializer into the connection's output buffer; `Body.File` is
  sendfile, `Body.Stream` is chunked and holds the connection, and `Takeover`/`detach` hands the
  fd to the handler.

  **Done when:** a socket test drives keep-alive, pipelining and a takeover on one connection;
  10k requests over 64 connections recycle every buffer and leak no memory; `App.stop` drains
  within the timeout.

- [ ] **13.3 Limits, shutdown and transport selection** (D142)
  `Limits` are enforced before the body is read and the concurrency slot is released on every
  path. An application picks the transport by importing `vix.adapter.own` instead of
  `vix.adapter.fast`, so the handler does not change and `Options` gains no field.
  `-prealloc` stays opt-in and measured (E121: 0.589 against 0.340 under GC).

  **Done when:** every limit trips with its status on the own adapter too, and the e2e
  benchmark reports both transports side by side.

- [ ] **13.4 The comparison** (D142)
  `benchmarks/e2e.v` gains the own transport and the row is recorded against `vfast_bare`
  (0.226), `vix_gc` (0.340) and `go_fasthttp` (0.313) of E121 on the same host.

  **Done when:** the numbers are `E*` entries with the command and the flags, and a regression
  over 20% against the `fasthttp` adapter blocks the phase.

- [ ] **13.5 TLS and HTTP/2 stay out** (D142)
  Recorded, not built: TLS would wrap the `Conn` and put the handshake on the loop, and HTTP/2
  is a stream rather than a connection, so it is a separate adapter over the same `serve_into`.
  Both go to the backlog.

  **Done when:** the two rows are in `v0.2 backlog` and no field was added for them.

**Gate**

```
v test .
v -prod run benchmarks/e2e.v
v -prod run benchmarks/soak.v -- --seconds 60
```

**Size:** ~1.2k lines + tests.

---

## Order rationale

- **Test client before the limits and the adapter** (4.4–4.6 before 4.7 and 5): the adapter is
  the riskiest and slowest part, so everything else must be verifiable without it; the client
  is what makes that true, and it forces `reset()` to be correct early (R2).
- **Router before groups**: groups are prefix + middleware accumulation over the same registration
  path.
- **Middleware last**: the only layer writable against a stable core, and the easiest to cut
  (R4).
- **Limits in phase 4, not phase 6**: a server without a body limit is a liability, not a
  feature.
- **Allocations before M5** (7b before 8): the socket and dispatch rows M5 records would
  otherwise measure the copies, and a three-line fix afterwards invalidates every `E*` in the
  phase.
- **Kit before the second adapter** (12 before 13): the serializer is 43 ns and the arena
  lifecycle is D87; a copy drifts, a move does not.
- **Own transport after the release** (13 after 11): it replaces a working adapter, so 0.1.0
  ships on `fasthttp` and the own transport is compared against it on the same host.
- **Ownership transfer after the adapter** (8 after 5): the fd belongs to the adapter, and a
  takeover is the adapter's second write mode; it cannot exist before there is a connection to
  hand over.
- **`spawn` before the hub** (8 before 9): the API is the same and the spawn runtime proves it
  with a fraction of the code, so the hub is built against a working contract rather than a
  guess. When V gains green threads, `rt` changes and the hub stays.
- **Protocols last** (10 after 9): WS and SSE are consumers of the byte-level hub; building
  them first would put the protocol's needs into the loop.

## v0.2 backlog

| item | source |
| --- | --- |
| `nethttp` adapter (in-process TLS, HTTP/2) | D24, D54 |
| `plugin/validate` — attribute schemas on DTOs | D32, D33 |
| OpenAPI — read-API on `Router` + `plugin/openapi/` submodule (proposal, see below) | D35 |
| partial hijack: the adapter writes the head, the handler writes the body | D133 (full hijack now) |
| takeover on HTTP/2 — a stream, not a connection | D24, D133 |
| TLS on a detached connection — the adapter would own a TLS conn | D24, D133 |
| named routes: template helpers, `path_for` in HTML | D36 |
| session, CSRF, auth helpers | deferred |
| job queue — retries, scheduling and a durable store, as a separate library over `vix.pool` | D146, phase 19 |
| channel and presence — topics, an event envelope and a member registry, as a separate library over `vix.plugin.ws` and `vix.hub` | D137, D143, phase 20 |
| router memory: flat edge list with a linear→map hybrid | D50, E72 |
| request scratch as a public feature | D30 |
| `Date` response header: IMF-fixdate cached per worker, `send_date` option | deferred (engine feature; cf. viltrum) |
| per-route body limit with a streaming adapter that matches the route before reading the body | D77, D82 |
| green threads (M:N): `rt` and `hub` swap their task implementation, arena and `scratch` become per-task | D65, R9, D135 |
| ranged `File` body — a slice a handler chooses, with `Content-Length` and sendfile (see below) | D90, E133 |
| own transport: TLS on the loop — the handshake would run on the reactor | D142, D24 |
| own transport: HTTP/2 — streams, not connections, so a second adapter | D142, D24 |

## Risk checkpoints

| phase | check |
| --- | --- |
| 1 | `sizeof(Ctx) <= 384`, `reset()` allocation-free, state type mismatch errors |
| 2 | 1000 routes within 20% of 10 routes (E93) |
| 3 | chain composed once; 3 middleware layers ≈ 9 ns |
| 4 | `reset()` complete after 10k client requests |
| 4 | each limit trips with its status and returns its concurrency slot |
| 4 | a shutdown refuses new requests, waits for the running ones and is bounded by the timeout |
| 5 | 10k-request soak under `-prealloc` with bounded RSS; heap flat in the 60 s soak |
| 5 | `scratch` is leased per request, never thread-local (D65) |
| 7 | every example builds with `-prod` on linux and macos |
| 7b | the no-middleware in-process row is 0 B/op; no row regresses over 20% |
| 8 | a detached connection is closed by `App.stop` within the timeout; the hot path regresses under 20% |
| 8 | 200 spawned connections: RSS and thread count recorded as `E*` |
| 9 | 10 000 idle connections with bounded RSS on linux and macos |
| 9 | a slow peer is closed at the limit and never grows the process |
| 10 | WS handshake and frames conform; SSE heartbeat fires on an injected clock |
| 12 | e2e and the write benchmark stay within 2% of E112 and E121 |
| 13 | the parser is under 100 ns on a 500 B request; e2e is 0.25 µs/req or better |
| 13 | keep-alive, pipelining and takeover on one connection; 10k requests recycle every buffer |

## Appendix — decision coverage

Every decision in `SPECIFICATION.md` and the phase that implements it. A decision with no phase is a
gap; a phase with no decision is scope creep. D133–D142 are reserved by milestones M5 and M6:
the normative text lands in `SPECIFICATION.md` with the task that implements it, and until then
the row is a plan, not a decision.

| decision | phase |
| --- | --- |
| D0 language is V | — (context) |
| D1 composable core | 0, 6 |
| D2 server adapters | 4.3, 5 |
| D3 centralized routing | 2, 3 |
| D4 handler returns response | 1.9 |
| D5 v0.1 = core only | 11.1 |
| D6 audience | — (context) |
| D7 middleware model | 1.9 |
| D8 two tiers of state | 1.6 |
| D9 module layout | 1, 5, 6 |
| D10 router semantics | 2.2 |
| D11 no veb dependency | 0.2 |
| D12 extractors (superseded) | — |
| D13 response API | 1.7 |
| D14 errors | 1.8, 4.9 |
| D15 static | 6.1 |
| D16 testing | 4.4–4.6 |
| D17 concurrency contract | 1.2, 4.1 |
| D18 Ctx lifecycle | 1.5, 5.5 |
| D19 bootstrap + env | 4.2 |
| D20 SSE + files, no WS (the WS half superseded by D143) | 5.3 |
| D21 definition of done | 7, 8 |
| D22 handler signature | 1.9 |
| D23 Response/Body | 1.7 |
| D24 fasthttp first | 5 |
| D25 manual parsing | 1.3 |
| D26 four middleware levels | 3.1, 3.2 |
| D27 controllers | 3.3 |
| D28 before/after sugar (partly superseded) | 1.9 |
| D29 dependencies via App | 1.6, 4.1 |
| D30 global state in App | 4.1, 5.4 |
| D31 no conn-in/conn-out | 1.7 |
| D32 attributes for validation | — (v0.2) |
| D33 validate deferred | — (v0.2) |
| D34 response sugar on Ctx | 1.7 |
| D35 no OpenAPI | — (v0.2) |
| D36 named routes | 2.4, 2.5 |
| D37 small Ctx (partly superseded by D58) | 1.2 |
| D58 raw request behind one pointer | 1.2 |
| D59 bare query component, `+` as a space in values | 1.3, 5.1 |
| D60 allocation-free query scan | 1.3 |
| D61 raw header block, lazy materialization | 1.3, 5.1 |
| D62 `get_opt` instead of `try_get` | 1.6 |
| D63 response value shapes | 1.7 |
| D64 per-request prealloc arena in the adapter | 5.5 |
| D65 arena and worker state belong to a task, not a thread | 5.4, backlog |
| D66 `HttpError` shape, `fail`, error rendering | 1.8, 4.9 |
| D67 `HeaderName` enum, string storage | 1.11 |
| D38 naming strategy by scale | 2.4, 2.6 |
| D39 partial naming, route_id | 6.2 |
| D40 per-module enums | 2.4 |
| D41 relative enum paths | 2.4 |
| D42 third-party middleware | 6.4a, 6.4c–d, 7.1 |
| D43 chain composed once | 1.9, 3.2 |
| D44 coupling to vix types | 1.9 |
| D45 one core module | 1–3 |
| D46 prealloc forces reuse | 5.5 (superseded in part by D64) |
| D47 private borrowed data | 1.2 |
| D48 GC as a test target | 5.8 |
| D49 app keep-alive anchor | 4.1 |
| D50 router memory deferred | 2.1, backlog |
| D51 copy-by-default | 1.4 |
| D52 Response by value | 1.7 (documented) |
| D53 state type tag | 1.6 |
| D54 TLS out of scope | 4.2, 7.2 |
| D55 around is primary | 1.9, 3.4 |
| D56 raw escape hatch | 1.4 |
| D57 `after` removed | 1.9 |
| D68 `path_for` encoding, sorted names, `check_names` | 2.5 |
| D69 `RouteOpts`, generic `handle`, fallible groups, nil-safe accessors | 1.3, 2.3, 3.1, 4.1 |
| D72 adapters are values, no registry | 4.3 |
| D73 `configure` merges the unset options | 4.3 |
| D76 request limits are enforced by the dispatcher | 4.7 |
| D77 a route declares its own body limit (superseded by D82) | 4.10 |
| D78 graceful shutdown, `stop`, signal watcher | 4.8 |
| D79 panic recovery, `error_handler`, `on_status` | 4.9 |
| D80 the hooks take a mutable context | 4.9 |
| D81 the fasthttp adapter maps without copying | 5.1 |
| D82 one body limit per application | 4.7, 5.1 |
| D83 the adapter owns the HTTP/1.1 serializer | 5.2 |
| D86 the scratch slot is leased by the dispatcher | 5.4 |
| D87 the request arena owns the request, reuse_ctx does not apply | 5.5 |
| D90 a File response answers one byte range | 5.7 |
| D91 header spellings come from HeaderName, request_header is public | 5.7 |
| D113 panic recovery stays in the dispatcher, no `recover` middleware | 4.9, 6.3 (removed) |
| D114 request id middleware, durable response headers, `vix.uuidv7` | 6.4a |
| D115 global middleware wraps the dispatcher | 6.4b |
| D122 CORS middleware, preflight answered before the match | 6.4c |
| D123 timeout middleware narrows the request deadline, `Request.shorten_deadline` | 6.4d |
| D124 the request body is a `BodySource`, read once | 6b.1 |
| D125 a stream producer writes into `io.Writer` | 6b.2 |
| D126 a streamed body is read into the string's own buffer | 6b.1 |
| D127 the body limit is the only multipart limit | 6b.3 |
| D128 a handler decodes a JSON body through `Request.json` | 6b.5 |
| D130 a streamed body reports whether it was drained; the adapter drains or closes | 6b.6 |
| D131 a streamed file part spills to a temp file past a threshold, a buffered one stays a view | 6b.7 |
| D133 ownership transfer: `Conn`, `Takeover`, `Ctx.takeover`/`detach`, full hijack | 8.1, 8.3 |
| D134 the adapter hands the connection over and never touches it again | 8.2 |
| D135 the spawn runtime (`vix/rt`) is the default until green threads land | 8.4 |
| D136 `vix/hub`: one epoll + kqueue loop, self-pipe wake, timer heap, owned by `App` | 9.1, 9.4, 9.5 |
| D137 the hub is byte-oriented; protocols are plugins; a slow peer is closed | 9.2, 9.3 |
| D138 the SSE head is built by the runtime; SSE stays a layer on the hub | 8.5, 10.2, 10.3 |
| D139 the adapter may pre-seed the request slices; the core keeps capacity | 7b.3, 12.2 |
| D140 the request path borrows before it copies — the method and a header lookup | 7b.1, 7b.2 |
| D141 the application owns the optional hub | 9.4 |
| D152 the serializer and the arena lifecycle live in `adapter/kit` | 12.1, 12.2 |
| D142 the own transport is an adapter over `serve_into` with N workers and no core API | 13.1–13.5 |
| D143 WebSocket is a plugin on the hub; it owns the handshake and the framing | 10.1 |
| D144 The hub's state is owned by the loop; `post`, `on_shutdown`, `write_owned`, `pending_limit` | 10.1 |
| D145 The WS surface carries the handshake and the close; bad close and oversized message are errors | 10.1 |
| D146 blocking work runs on a bounded application-owned worker pool | 18.1–18.3 |
| D147 SSE on the hub is a plugin; a stream is a handle, its head is the runtime's, a heartbeat is a tick with no traffic | 10.2 |
| D148 a form is one accessor over both encodings, the parsed form is cached on the request | 7c.1 |
| D149 a group registers its own root with an empty target | 7c.2 |
| D150 `Response.file()` sets the guessed MIME type when the response is built | 7c.3 |
| D151 the test client has an opt-in cookie jar, `TestResponse.cookies()` always parses | 7c.4 |
| D152 the serializer and the arena lifecycle live in `adapter/kit` | 12.1, 12.2 |
| D153 `url.local_path` is the redirect guard, re-exported as `safe_return_to` | 7c.6 |
| D154 `Request.target()` returns the raw origin-form request target | 7c.7 |
| D155 `Response.delete_cookie(name)` expires a host-wide cookie | 7c.8 |
| D156 the test client can seed the cookie jar | 7c.9 |
| D157 the per-worker scratch is `kit.Worker`, so an adapter derives the `-prealloc` lifecycle | 12.2 |
| D158 the route table is a read-only snapshot of the registration and it carries the method | 14.1 |
| D159 a dev error page shows the request identity and the near patterns of a 404 | 15.1 |
| D160 a session is request-scoped state behind a `Store`, and the cookie store is the default | 16.1 |
| D161 csrf is a session-bound token, checked on every unsafe method | 16.2 |
| D162 auth is a session id, a loader and two middlewares | 16.3 |
| D163 config is a convention that returns `vix.Options`, not a module | 17.1 |
| D166 a session id is a bearer token: random, killed by a rotation, and `Vary: Cookie` | 16.1 |
| D166 a login retires the CSRF token handed out before it | 16.2 |
| D167 `ws.broadcast` frames a message for a topic | 20.1 |

## Deferred design note — OpenAPI (v0.2)

**Status: proposal.** D35 stands until the author supersedes it. This note records the shape
that survived investigation so it is not rediscovered; it adds no task to v0.1.

A middleware cannot generate the document: `Middleware = fn (Handler) Handler` sees neither the
router nor the route table, and a `Handler` value carries no type or attribute (E39), so a schema
cannot be derived from traffic. The document is a startup artefact served by an ordinary route.

**Shape (variant B): a read-only route table in the core, everything else in `plugin/openapi/`.**

Core additions:

- *(delivered by 14.1, D158)* `RouteEntry.method`, `pub struct RouteInfo { method, path, name,
  has_params }`, `Router.route_table()` and `App.route_table()`.
- `Router.pattern_for[T](name T) !string` — `path_for` without filling placeholders, so a
  documented path cannot drift from the registered one.

`plugin/openapi/` is a submodule (`module openapi`, imported as `vix.plugin.openapi`, dependency
openapi -> vix, D9):

```v wip
@[heap] pub struct Doc // required: the methods return &Doc (E4/E5)
pub fn new() &Doc
pub fn (mut d Doc) operation(method vix.Method, pattern string, opts OperationOpts) &Doc
pub fn (mut d Doc) request[B](method vix.Method, pattern string) &Doc
pub fn (mut d Doc) response[S](method vix.Method, pattern string, opts ResponseOpts) &Doc
pub fn (d &Doc) check(app &vix.App, strict bool) !void
pub fn (d &Doc) build() Spec
```

Several response statuses are repeated generic calls (`response[User](.post, p, status: 201)`),
which is why attributes were rejected: a duplicate attribute is a compile error (E37) and an
attribute argument cannot carry a type. `tags`, `summary` and `description` are fields of an
`@[params]` struct, not attributes.

**String routes.** A named string route resolves through the same `route_key`/`names` path as
`path_for`, and a group prefix is already baked into the stored name. An anonymous route has no
entry in `names`: pass the literal pattern to `operation()` and let `check(app, strict: true)`
verify it against `route_table()`. Naming the route is the cheaper option.

**Field constraints** (`min`, `max`, `minLength`, `pattern`, `enum`) come from typed attributes
declared in `vix` and read in `plugin/openapi`; they are the same schemas
`plugin/validate` will use (D32).
Two verified traps:

- iterate with `$for a in f.attributes`, never `for`: a runtime loop compiles and silently
  matches nothing;
- `f.typ` is a numeric TypeID with no public name mapping, and a field's `[]T` element type is
  not exposed, so a nested array of structs stays `array` without `items`. A top-level
  `response[[]User]` works because `typeof[[]User]().name` is the full type string.

**Open questions before this becomes a decision**

- Supersede D35 with the read-API shape, or keep the builder and accept R8 drift?
- Do the constraint attribute schemas belong in `vix` (shared with `plugin/validate`) or in
  `plugin/openapi`?
- Is `strict` the default in `check`, or opt-in?
- One content type per status, or several (`application/json` vs `application/problem+json`)?
- JSON only first, or YAML in the same task?

**Gate when implemented:** `v test .`; a test that `check` fails on an undocumented route and on
a documented route that does not exist; a test that `pattern_for` survives a group prefix; a
`-prod` build of an example that serves the document.

## Deferred design note — blocking work off the loop (D146)

**Status: proposal.** D146 records the shape; it is not scheduled and adds no task to v0.1.

V has no async/await and `spawn` is an OS thread, so a Tokio-style task executor cannot exist.
The two halves a handler needs already map onto the hub: `Hub.post` runs a closure on the loop
thread, which is where hub state may be mutated (D144), and `Client.write` is safe from any
thread (D137). What is missing is a **bounded** place to run a blocking call — a database
driver, an SDK, a CPU-heavy encode — without a thread per call (E161) and without stalling the
loop (D137).

**Shape.** `pool/` is a top-level runtime primitive (D9), `module pool`, imported as `vix.pool`.
`App.pool(opts pool.PoolOpts) !&pool.Pool` creates one pool per application, the way `App.hub`
does (D141), and `App.stop` closes it after the hub under the same `shutdown_timeout`.

```v wip
pub struct PoolOpts {
	workers int = 0   // 0 = runtime.nr_cpus(); > 4096 is an error
	queue   int = 256 // jobs that may wait; the backpressure
}

pub fn new(opts PoolOpts) !&Pool          // the primitive: rt, tests, benchmarks
pub fn (mut p Pool) submit(job fn () !) ! // never blocks; error when full or closed
pub fn (mut p Pool) close()               // stop accepting, drain, join
```

A job runs inside a recover frame; a panic or a returned error is logged and the worker keeps
serving. There is no handle to await and no cancellation, because a blocking call cannot be
cancelled: a job reports by writing to a `hub.Client` or by posting a state change to the loop,
and a non-loop caller that needs a result uses a channel of its own. Jobs are FIFO; completion
order is not, so per-connection ordering stays the caller's job.

The queue is latency, not throughput: at eight workers and a 50 ms job, 256 queued is about
1.6 s of wait, so a larger queue only adds wait and the earlier `busy` answer is better. A
`workers` value above 4096 is refused, because a typo must not create thousands of threads.

**Decided (D146).** `workers` 0 = `runtime.nr_cpus()`, raised by an I/O-bound app; `pool/` is
top-level, not `hub/pool.v`; `submit` has no handle and logs the job's error; `stop` drains,
never drops, and reports a stuck job at the deadline; `pool.new` is public and `App.pool`
wraps it.

**Gate when implemented:** a test that overfills the queue and gets an error, not a hang; a
panicking job does not stop the pool; `stop` drains within the deadline; a hub benchmark with a
50 ms blocking job per message keeps the loop's p99 unchanged (a new `E*`).

## Deferred design note — ranged file body and a shared arena (v0.2)

**Status: proposal.** D90, D101 and D102 stand until the author supersedes them. This note records
the two things a second adapter cannot get from the core today, so neither is rediscovered; it adds
no task to v0.1.

### A file slice the handler chooses

`Body.File` carries a path, so the only slice a `File` can express is the one the *request* asked
for: the adapter reads `Range` and computes the offset itself (D90, D102). A handler that must send
bytes `[a, b)` of a file for its own reason — a video segment, a member of an archive, a range it
derived from its own data — has no way to say so. It falls back to `Text` (a copy of the slice) or
to `Stream` (chunked, `Connection: close`, one worker held for the whole body, D85).

The shape that would fix it:

```v
pub struct File {
pub:
	path   string
	offset i64
	length i64 // -1 is the whole file from `offset`
}
```

- Cost: +16 B in `File`, `Body`, `Response` and `Ctx` (E133), which breaks the pinned
  `sizeof(Response) == 120` and `sizeof(Ctx) <= 384`. Raising the budget is a decision with a new
  `E*`, not a side effect of a feature.
- `File{path}` must keep meaning the whole file, so `length` needs a sentinel and a zero-length body
  must stay expressible.
- The adapter needs `sendfile` with an offset. The `fasthttp` deferred file streams from 0, so only a
  new adapter can honour it; `net.http` cannot, because it buffers (D24).
- Open questions: two `i64` fields, or an `@[params] FileRange` the caller names? Does an `offset`
  with no length mean "to the end" for a file whose size the handler does not know?

### Arena helpers a second adapter can share

*(Superseded by D152: the kit lives in `adapter/kit`, not in the core, so `Ctx` needs no
`$if prealloc` branch. Kept for the reasoning.)*

`arena_begin`, `arena_leave`, `arena_free_after`, `arena_end` and `stable_path` are private to
`adapter/fast` (~60 lines), so a second adapter re-implements the `-prealloc` lifecycle D87
describes: one scope per request, leave it before serializing, copy an arena-owned file path into a
per-worker buffer, free it after the write, abandon it on a panic.

The shape that would fix it: the four scope helpers in the core under `$if prealloc`, with the same
contract, and `stable_path` left to the adapter, because the buffer it copies into is the adapter's
per-worker scratch.

- Open questions: does the core own the scope, or hand out a `RequestArena` value the adapter opens
  and closes? Does the in-process test client share it, so a handler test exercises the same arena
  as the transport?

**Gate when implemented:** `v test .` and `v -prod test .`; a `-prealloc` build of the second
adapter; `sizeof(Ctx)` recorded as a new `E*` if a ranged body is added.
