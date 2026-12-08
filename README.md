# vix

A small web framework for V with a dependency-free core.

vix is designed around a few ideas:

- **Composable core.** A handler is a function, a plug wraps a handler, and the plug chain is
  composed once at registration, never per request.
- **A small request object.** `Ctx` carries only what a handler needs; data borrowed from the
  adapter stays private behind copying accessors.
- **Typed routes.** A route enum gives compile-checked names and `url_for` without runtime
  string lookups.
- **Measured, not guessed.** Performance claims live in `SPECIFICATION.md` as measured facts,
  each with the command that produced it.

## Status

Pre-release. The core (routing, plugs, pipelines, `Ctx`, responses, limits, shutdown and the
in-process test client) and the `fasthttp` adapter are implemented. The serializer, file and
stream responses, context reuse and the example server are still open. The plan to `v0.1.0` is
in `ROADMAP.md`.

## Documentation

- [`SPECIFICATION.md`](SPECIFICATION.md) — normative architecture decisions and measured facts.
- [`ROADMAP.md`](ROADMAP.md) — phase-by-phase plan and gates.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — the gate, style, tests and commit rules.
