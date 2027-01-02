# AGENTS.md

For AI coding agents working on `vix`. Human contributors read `CONTRIBUTING.md`; it is the
source of truth for the gate, style, tests and commits. `SPECIFICATION.md` is normative for
architecture and API. This file does not repeat either — it adds the rules an agent gets
wrong.

## Role

- `vix` is a dependency-free V web framework. Keep changes minimal and reviewable.
- The author makes product decisions. If a requirement, an API shape or a file location is
  ambiguous, ask instead of inventing one.
- Work one task at a time. New capabilities follow the placement rule in `SPECIFICATION.md`
  (D280); do not add a backlog of your own.
- Do not put domain layers (channels, presence, rooms, jobs) into core or `src/plugin/`; keep them
  in `examples/` or a separate library.

## Where to look

| Source | Use it for |
| --- | --- |
| `README.md` | public behaviour, quickstart, limitations |
| `SPECIFICATION.md` | normative decisions (`D*`) and measured facts (`E*`) |
| `CHANGELOG.md` | release history |
| `CONTRIBUTING.md` | gate commands, formatting, tests, commit style |
| source and doc comments | the API contract; `v doc` renders it |

Keep a fact in one place. If a rule lives in `CONTRIBUTING.md` or `SPECIFICATION.md`, link to
it instead of copying it here.

## Boundaries

- Do not commit or push. `git commit` only on an explicit direct request; `git push` never.
- Do not delete files that existed before the task without confirmation.
- Do not change the public API, a field of `Ctx`/`Request`/`Response`/`Reply`, or a decision in
  `SPECIFICATION.md` without an explicit decision from the author. Supersede an old decision,
  never edit it silently.
- Do not add speculative types, fields, options or abstractions. Every addition needs a named
  consumer in the current task.
- Never change a test to hide a failure. If a test fails for a reason unrelated to the change,
  report it and leave the code alone.
- Do not leave debug output, commented-out code or unused imports.

## Module layout

Sources live under `src/` (`module vix`, declared by `base_url: 'src'` in `v.mod`);
subdirectories of `src/` are submodules (`src/adapter/kit/` → `module kit`, imported as
`vix.adapter.kit`). `vix/` holds exactly one file, `alias.v`, which aliases the import path
`vix` to `@VMODROOT/src` (D290). It carries no code: adding a `.v` file to it makes the module
import itself.

## Gate

The gate is `v make.vsh check` plus the example build, both described in `CONTRIBUTING.md`;
do not restate the commands or their caveats here.

## Required checks by scope

| Change | Check |
| --- | --- |
| docs only (`.md`) | `v check-md .` |
| `src/ctx.v`, `src/resp_head.v`, `src/response.v`, `src/chain.v` | `v test .`, plus `v -prod run benchmarks/ctx.v` |
| `src/tree.v`, `src/router.v`, `src/route.v` | `v test .`, plus `env VIX_BENCH=1 v -prod -stats test src/router_bench_test.v` |
| `src/group.v`, `src/pipeline.v` | `v test .`, plus `v -prod run benchmarks/middleware.v` |
| `src/middleware/` | `v test .` |
| anything touching the hot path | a benchmark run, with the number recorded as `E*` |

A regression over 20% in a benchmark blocks the change. Where a benchmark lives is decided by
what it must reach — see *Benchmarks* in `CONTRIBUTING.md`; never widen the API for one.

## V idioms and verified pitfalls

Every item below was confirmed by compiling, and the evidence is in `SPECIFICATION.md`.

- **Use vlib before writing your own**: `strings`, `strconv`, `time`, `net`, `json2`.
- **`string.int()` is silently lossy** (`'12abc'` → 12, overflow clamps). Parse with
  `strconv.parse_int`/`parse_i64` and return an error (E11).
- **`json` is gone in 0.5.3**; use `json2.decode[T]` / `json2.encode` (E14).
- **`@[heap]` is required only for controllers** — a bound `&self` method value cannot escape
  otherwise. Storing `&T` in `Ctx` needs no attribute; `&T{}` already heap-allocates (E4, E5,
  E76).
- **Custom errors must embed `Error`**: `struct HttpError { Error ... }` plus a `msg()` method.
  A struct cannot be named `Error` at all, and a field named `msg` collides with the method
  (E58, E61).
- **An Option cannot be propagated with `!`** inside a handler that returns `!`. Use
  `or {}` or `!`-returning accessors (E59).
- **Closures must list their captures**: `fn [users] (mut g Group) { ... }` (E56).
- **`...args` spread corrupts optionals** — never use it for handler dispatch (E26).
- **A closure inside a generic function must list the type parameter**: `fn [loader] [T] (next
  vix.Handler) vix.Handler { ... }`, or the compiler asks for the generic in the "anon fn generic
  list". A generic call from inside such a closure works (`put_user[T](mut c, user)`), which is how
  `auth.new[T]` stores `&T` in the request state.
- **Options belong in a trailing `@[params]` struct**, so call sites name every value and the
  compiler checks the names (E63).
- **`-prealloc` is not supported by vix**: every build uses the ordinary heap, and a
  compile-time guard rejects the flag (D234).
- **Generic struct + pointer parameters are not type-checked** (`set(Key[User]{}, &Post{})`
  compiles). Do not build a typed-key API on that; use a runtime type tag (E70).

## Performance rules

The hot path is measured, not guessed.

- No `map` fields in request-scoped structs; use slices of `KV` (a map field costs 33 ns per
  response, E44).
- The middleware chain is composed once, at registration. Composing per request costs 60x (E64).
- Borrowed adapter data stays private; handlers see copying accessors. `raw_*` is an opt-in
  escape hatch with a doc comment that says so (D47, D51, D56).
- Do not add an allocation to the request path without a measurement showing it is necessary.
- A new number goes into `SPECIFICATION.md` as an `E*` entry with the exact command and flags.
  A claim without a number is a guess.

## Decisions and docs

- A behaviour change starts in `SPECIFICATION.md`: add a decision with its rationale and the
  evidence, then implement.
- Do not renumber or rewrite existing decisions. Mark them `*(superseded by DNN)*`.
- Public symbols need a doc comment that starts with the name; the comment is the input of
  `v doc -m -f md -o bin/docs .`.
- A doc comment explains the contract; it does not cite `D*`/`E*` ids. The decision and its
  evidence live in `SPECIFICATION.md`. Commit messages do not cite ids either.
- Write documentation short and substantive: the contract, not the implementation. Use an
  example where it explains more than prose would, and nowhere else.
- `README.md`, `SPECIFICATION.md`, `CHANGELOG.md` and `CONTRIBUTING.md` have distinct roles;
  do not copy a section between them.

## Debugging

Verified flags in 0.5.3:

- `-keepc` — keep the generated C next to the binary.
- `-showcc` — print the C compiler command.
- `-g` — debug info; `-cg` — emit C with line annotations.
- `-printfn main__main -o out.c file.v` — print one generated C function.
- `-show-timings` — per-stage compile time.

Remove every temporary debug flag before finishing.

## Before finishing

1. Format, then run the gate above. Report the exact commands and their results.
2. Self-review the diff: correctness, edge cases, names, imports, no leftover debugging.
3. Confirm touched paths with `git status` — do not include unrelated files.
4. Report: what changed, what was run, what was skipped and why, and any behaviour change.
   Be concise; do not restate the diff.
