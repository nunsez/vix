# Contributing to vix

vix is a small, dependency-free V web framework. The process is deliberately lightweight:
there is no CLA, no issue template and no review board — just a gate that must be green and a
spec that must stay true.

Read `SPECIFICATION.md` before changing behaviour. It is the normative document: every
non-obvious choice has a decision id (`D*`) and every measured fact has a fact id (`E*`).
`ROADMAP.md` is the plan; this file is the process.

## Requirements

- V 0.5.3, commit `b95e3f08f` or newer (`v version`). vix builds and runs on the ordinary
  heap; a `-prealloc` build fails at compile time (D234).
- No dependencies. The root module imports only the V standard library; `adapter/fast`
  imports `fasthttp` and nothing else. A new dependency needs a decision in
  `SPECIFICATION.md` first.

## Before you send a change

Run the gate from the repository root:

```bash
v make.vsh check
```

`make.vsh` runs `no-thread-state`, `check-md`, `docs`, `fmt -verify`, `vet -W` and `test` in
that order; the flows are listed by `v make.vsh help`. The optional OpenSSL TLS backend is
checked separately with `v make.vsh openssl`, which needs OpenSSL headers and libraries; it is
not in the default gate because the default build is dependency-free. `no-thread-state` fails
on `__global`, `@[thread_local]` and `-enable-globals` in the tree: request state belongs to a
request or an application value, never to the thread that happens to run it (D65).

A test that needs a compilation mode declares it on the file, as V's own suite does; the gate
runs the default mode and does not run the suite in other modes. A test that measures
allocations asks the heap whether it is accounted at all: `-gc none` reports 0 bytes (E85), so
the measurement would be a false pass and the test skips instead.

`v test .` is recursive and already covers `adapter/`, `middleware/`, `examples/` and
`benchmarks/`. Do not write `v test ./...` — V does not accept it.

`v build .` fails on a library root by design (`project must include a main module`); build
an example instead: `v -o bin/hello build examples/hello`.

## Module layout

Sources live at the **repository root**: `v.mod` says `name: 'vix'` and root files say
`module vix`. V resolves an import by directory name, so `import vix` from a submodule would
only find the root when the checkout is itself named `vix`. `vix/alias.v` removes that
requirement:

```v ignore
@[alias: '@VMODROOT']
module vix
```

It is the only `vix/` directory allowed, it holds no code, and it makes `import vix` and
`import vix.test` resolve to the root in any checkout — a worktree, an extracted release
tarball, a differently named clone.

A subdirectory is a submodule, and its name is both the module name and the import path:
`middleware/session/` is `module session`, imported as `vix.middleware.session`, and
`adapter/kit/` is `module kit`, imported as `vix.adapter.kit`. `examples/*` are `module main`:
they are built, not imported. A subdirectory that would need a different module name is a
reason to rename the directory, not to add an exception.

Dependency direction is always inward: adapter → core, middleware → core, never the reverse.
Submodules cannot reach each other through the root without a cycle, so anything shared lives
in the root module.

## Formatting

- `v fmt -w` on every `.v` file; tabs, LF endings, no manual alignment.
- Markdown: lines at 100 characters or fewer (`v check-md` enforces it for prose; long table
  rows in `SPECIFICATION.md` are tolerated as warnings).

## Naming

- `try_*` marks an attempt that can fail and may have a side effect (`try_lock`, `try_borrow`).
  `*_opt` marks a lookup whose absence is a normal answer (`get_opt`, `value_opt`, `tr_opt`).
  Do not use `try_` for a pure getter: `get` returns `!T`, its optional form is `get_opt` (D62).
- Follow the stdlib for everything else; a new name that has a stdlib equivalent uses it.

## Unsafe

- Compare a pointer with `isnil(p)`, never `p == unsafe { nil }`. It is the same check without
  an `unsafe` block, so `unsafe` stays where it is unavoidable.
- A pointer field still needs `unsafe { nil }` in its initializer: V rejects a bare `nil`
  there with `nil is only allowed in unsafe code`.
- A nil **interface** has no `isnil` spelling: `isnil` returns false for it. Compare it with its
  typed nil (`w == io.Writer(unsafe { nil })`) and say why in a comment; `vlib` does the same.
  This is the only comparison that keeps `unsafe`.

## Closures

- **A captured pointer is listed without `mut`.** `fn [log]` on `log &Log`, not
  `fn [mut log]`. A `mut` capture stores the address of the variable that holds the pointer, so a
  middleware created inside another closure — a group closure, for instance — keeps a reference
  to a frame that is gone by the time the handler runs (E94).
- `mut` is for value state: `fn [mut limiter]` on `mut limiter Limiter` is owned by the closure
  context and survives the function that created it.
- A captured pointer still mutates its target: a `mut` method on a `&T` is callable from a value
  capture. A field write (`counter.n++`) is not — give the type an `inc()` method instead.
- Every closure lists its captures explicitly (`fn [users]`); V rejects the implicit form.

## Public API

- Every `pub fn`, `pub struct`, `pub const` and `pub enum` needs a doc comment that starts
  with its name. Doc comments are the input of `v doc -m -f md -o bin/docs .`.
- A doc comment explains the contract and its invariants, not the plan. Two sentences unless
  the contract is genuinely complex.
- A doc comment never cites a `D*` or `E*` id. The decision and its evidence live in
  `SPECIFICATION.md`; the comment states the contract, because the `v doc` output is read
  without the spec at hand.
- Anything that becomes `pub` is listed under *Public API* in the phase that adds it in
  `ROADMAP.md` and reviewed before the phase gate.

## Errors, panics and asserts

- Library calls return `!` or `?`; they never panic on user input. A bad parameter, a bad
  body or a missing route is an error the caller decides how to render.
- Log an error with `err.msg()`, never `'${err}'`: `IError.str()` appends `; code: N` when
  `code()` is above zero and ignores a concrete `str()`, so the log line would depend on an
  unrelated convention (E88).
- A struct that satisfies an interface declares it — `struct HttpError implements IError` —
  instead of relying on structural matching. The compiler then checks every method at the
  declaration (`'S' doesn't implement method 'code' of interface 'IError'`) rather than at the
  first `!` return, and a reader sees the contract where the type is defined.
- Panics are reserved for programming errors: a `Ctx` used after the request ended, a nil
  app, a misused `raw_*` accessor.
- **`assert` is stripped in `-prod` builds of normal code** — a library invariant written as
  `assert` disappears in production. Use an explicit check and return an error.
  Tests are the exception: `v -prod test .` keeps the asserts in `_test.v` files, so it is a
  valid gate.

## Concurrency

- No global mutable state. Per-process state lives in the user's `App` struct (D30); per
  request state lives in `Ctx`.
- `Ctx` is per request and never shared. It may be reused across requests only through
  `Ctx.reset()`, which must clear every request-scoped field. Correctness must not depend on
  whether reuse is on.
- Per-request scratch exists only through the key `App.scratch` registers and
  `ctx.scratch[T](key)` reads. An adapter's execution lane owns one `ScratchStore` and enters
  it for one request at a time, so the request path takes no lock; a request without a store
  gets a temporary one.

## Performance rules

The hot path is measured, not guessed. Before touching it:

- No `map` fields in request-scoped structs; use slices of `KV` (a map field costs 33 ns per
  response, E44).
- The middleware chain is composed once, at registration (composing per request costs 60x, E64).
- Borrowed adapter data stays private; handlers see copying accessors (D47/D51).
- Build strings without intermediate allocations: `write_string` takes a literal,
  `write_string2` a pair, `write_decimal`/`write_u_decimal` a number. `sb.write_string('${a} ${b}')`
  allocates the interpolated string first; `sb.write_string2(a, ' ')` does not.
- A performance claim needs a number. Run the benchmark, and if the number is new, record it
  in `SPECIFICATION.md` as an `E*` entry with the exact command and flags.
- A regression over 20% blocks a phase gate.

## Benchmarks

A benchmark lives in one of three places, and which one is decided by what it needs to reach:

- **Private internals** — a `*_bench_test.v` in the module that owns the private symbol (the
  root module for core internals, `adapter/fast/` for the adapter, `middleware/` for a middleware),
  gated by `VIX_BENCH`, so that `v test .` compiles it and returns without measuring:
  `env VIX_BENCH=1 v -prod -stats test router_bench_test.v`. A benchmark is never a reason to
  make a symbol `pub`.
- **Public API only** — a program under `benchmarks/` (`module main`), run with
  `v -prod run benchmarks/<name>.v`, which is the command an `E*` entry cites. A helper two
  benchmark programs share lives in `benchmarks/wire/` (`module wire`): `v run benchmarks/x.v`
  compiles that file alone, so a sibling `.v` file would not be part of the program.
- **A manual harness** — a directory under `benchmarks/` with its own runner, README and, when it
  has one, its own check. It measures against an external driver or another host, so it is not a
  program `v make.vsh bench` can run and not a row it should fail on: `bench_programs` lists the
  programs explicitly and a directory is never part of it. The HttpArena harness lives in the
  HttpArena repository, not here.

A benchmark measures its table twice and reports the second pass: the first pass pays for the
CPU frequency ramp, which is worth 2x on a row that costs nanoseconds (E93).

`v make.vsh bench` runs every benchmark in the tree — the `benchmarks/` programs, then the
`VIX_BENCH`-gated tests — and stops at the first failure. The soak is its own flow, because it
runs for a minute: `v make.vsh soak`.

## Tests

- New behaviour needs a test; a test must assert something meaningful.
- Table tests use a named struct with `input` / `expected` fields and a `const` array of
  cases — anonymous `[]struct{ ... }` literals do not compile in V.
- Tag table tests with `@[assert_continues]` so one run reports every broken row.
- Assert messages read `'<case>: expected X, got Y'`: the case first, then `expected` before
  `got`.
- Handler-level tests go through the in-process client (`test.new(app)`), not a socket. Socket
  tests exist only for adapter and wire behaviour.
- A test that proves absence (no allocation, no copy, chain composed once) needs a counter or
  a measurement, not a comment.

## Mocking

vix has no mocking layer, and does not need one: a dependency lives in the user's app struct
(D30), so a fake is another value of that field. Four patterns cover every test.

- **Dependency** — declare the field as an interface and build the app with a fake:
  `vix.new(&State{repo: &FakeRepo{}})`. A fake that records calls needs `mut:` methods on the
  interface; a handler then calls them through `ctx.app[State]().repo` with no extra binding.
- **Request-scoped value** — a test middleware that calls `ctx.set` before `next`. `ctx.state` is
  for values that belong to one request (a clock, a transaction), never for a dependency.
- **Handler** — build a small app with a stub route. An `App` is cheap, so a middleware or
  limit test does not need the real controller behind it.
- **Transport** — implement `vix.Server` and pass it to `App.run`; `server_test.v` does this to
  check the adapter contract without a socket.

## Testing an application

A test exercises the **real routes**, never a copy. Split the bootstrap in two: `build` returns
the whole application — routes, controllers, middleware, options — and `main` only adds the
transport.

```v ignore
fn build(db &DB) !&vix.App {
	app := vix.new(&State{ db: db })
	users := &Users{ db: db }
	app.routes(fn [users] (mut r vix.Router) ! {
		r.get('/users', users.index)!
	})!
	return app
}

fn main() {
	app := build(open_db())!
	app.run(http1.new(listen: [socket_server.tcp('', 8080)]))!
}
```

A test in the same package calls `build` with a fake and drives the result through
`vix.test.new(build(&FakeDB{})!)`. `v test .` accepts `_test.v` files next to `fn main` in
`module main`, so the routes a test exercises are the routes the binary serves. Anything
`main` does besides `listen` and `run` is a divergence between the two — it belongs in
`build`.

## Decisions and the spec

- A change to public API, router semantics, error shape or the performance contract starts in
  `SPECIFICATION.md`: add a dated decision with its rationale and the evidence, then
  implement.
- Never edit an existing decision silently. Supersede it (`*(superseded by D57)*`) so the
  history of the reasoning survives.
- Keep a fact in one place and link to it. `README.md` is the user-facing guide,
  `SPECIFICATION.md` is normative, `ROADMAP.md` is the plan. Do not copy a section between
  them.

## Generated files

There are none yet. `tools/gen_routes.v` will generate route enums for large applications;
its output carries a `Code generated ... DO NOT EDIT.` header and CI fails when it is stale.
Never edit such a file by hand — change the generator.

The API documentation under `bin/docs` is generated by the `docs` flow of `make.vsh`, which
the gate runs. `.vdocignore` in the root is part of that flow: `vix/alias.v` is `module vix`
too, and vdoc writes a page per module name, so without the rule the alias replaces the root
module's page with an empty one. Keep the rule when the alias moves.

## Commits

- One commit = one logical change.
- Message style: `area: short imperative summary`, for example
  `router: reject duplicate param names at registration`.
- Do not cite `D*`/`E*` ids in commit messages.
- Do not commit binaries (`bin/`), editor metadata or `.env` files.
- Do not push to `main` directly; open a branch and a pull request.

## Checklist

- [ ] `v make.vsh check` passes
- [ ] every example builds with `v -o bin/<name> build examples/<name>`
- [ ] new public symbols have doc comments and are listed in `ROADMAP.md`
- [ ] a behaviour change has a decision in `SPECIFICATION.md`
- [ ] a performance claim has a measured `E*` entry
