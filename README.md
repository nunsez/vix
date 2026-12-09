# vix

A small web framework for V with a dependency-free core.

vix is designed around a few ideas:

- **One context per request.** `Ctx` is the request to read (`c.param`, `c.header`,
  `c.body_str`) and the response to fill (`c.status`, `c.text`, `c.append_header`); a handler
  returns an error, not a response value.
- **Composable core.** A handler is a function, a middleware wraps a handler, and the
  middleware chain is composed once at registration, never per request.
- **Data stays private.** `Ctx` borrows the adapter's request behind copying accessors; a
  borrowed slice never leaves the module.
- **Typed routes.** A route enum gives compile-checked names and `url_for` without runtime
  string lookups.
- **Measured, not guessed.** Performance claims live in `SPECIFICATION.md` as measured facts,
  each with the command that produced it.

```v oksyntax
import vix
import vix.adapter.fast

fn hello(mut c vix.Ctx) ! {
	c.resp.text('hello')
}

// A middleware is any function from a handler to a handler.
fn traced(next vix.Handler) vix.Handler {
	return fn [next] (mut c vix.Ctx) ! {
		c.resp.append_header_custom('X-Request-Id', 'abc123')!
		next(mut c)!
	}
}

@[heap]
struct State {}

fn main() {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.use(traced)
		r.get('/', hello)!
	})!
	app.listen('127.0.0.1:8080')
	app.run(fast.new()) or { panic(err.msg()) }
}
```

## Status

Pre-release. The core (routing, middleware, pipelines, `Ctx`, responses, limits, shutdown and
in-process test client) and the `fasthttp` adapter (serializer, file and stream responses,
context reuse, the request arena) are implemented. Middleware, examples and the release are
still open. The plan to `v0.1.0` is in `ROADMAP.md`.

## Documentation

- [`SPECIFICATION.md`](SPECIFICATION.md) — normative architecture decisions and measured facts.
- [`ROADMAP.md`](ROADMAP.md) — phase-by-phase plan and gates.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — the gate, style, tests and commit rules.
