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

```v
import vix
import vix.adapter.fast

fn hello(mut c vix.Ctx) ! {
	c.resp.text('hello')
}

// A middleware is any function from a handler to a handler.
fn traced(next vix.Handler) vix.Handler {
	return fn [next] (mut c vix.Ctx) ! {
		c.resp.append_header_custom('X-Trace-Id', 'abc123')!
		next(mut c)!
	}
}

@[heap]
struct State {}

fn main() {
	app := vix.new(&State{})
	app.use(traced)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
	})!
	app.listen('127.0.0.1:8080')
	app.run(fast.new()) or { panic(err.msg()) }
}
```

## Reading a body

The body is read once, through one of three accessors, and all enforce
`Limits.max_body_size`: a body over the limit is a `413` before the handler sees it.

- `body_str` returns the whole body as a string. Use it for a form payload.
- `body_reader` returns an `io.Reader`. Use it for a body consumed as it arrives.
- `json` decodes a JSON body into `T` without the copy
  `json2.decode[T](c.req.body_str()!)` makes: a buffered body is decoded from a view of the
  adapter's buffer, and a malformed one is the framework's `400`, not a `500`.

```v
fn echo(mut c vix.Ctx) ! {
	c.resp.text(c.req.body_str()!)
}

fn create(mut c vix.Ctx) ! {
	user := c.req.json[User]()!
	c.resp.json(user)
}

fn count(mut c vix.Ctx) ! {
	mut reader := c.req.body_reader()!
	mut buf := []u8{len: 8 * 1024}
	mut total := 0
	for {
		n := reader.read(mut buf) or { break }
		if n == 0 {
			break
		}
		total += n
	}
	c.resp.text('${total} bytes')
}
```

A second read of the same body is a `500`, not an empty body: a handler uses one accessor,
never two, and `json` counts as a read. A `multipart/form-data` body has its own accessor,
`c.req.multipart()`, which parses the form and hands each part to the handler;
[`examples/upload`](examples/upload/main.v) is a working form with a field and a file saved
to the temp directory.

A buffered body is parsed in place, so a part is a view into it and nothing is copied. A
streamed one is parsed as it arrives: a part stays in memory up to
`MultipartOpts.memory_threshold` (1 MiB by default), and a larger *file* part is written to a
temp file under `temp_dir`, which the request removes after the handler. `Part.bytes()` and
`Part.save(dir)` work for either storage; a handler that wants the upload must save or move it
before returning.

```v
app.configure(
	multipart: vix.MultipartOpts{
		memory_threshold: 8 << 20
		temp_dir:         '/var/tmp'
	}
)
```

**Limitation.** The `fasthttp` adapter buffers the whole request body before the handler runs,
so `body_reader` reads from that buffer and saves no memory yet. There is no streaming adapter;
`body_str` is the accessor to use today. The spill path exists for one: with `fasthttp` a form
is always buffered, so its parts are views and no temp file is created.

## Request ids

`vix.middleware.request_id` gives every request an id and advertises it in the response, so a
client can quote the id of a request that failed and the logs can be searched for it:

```v
import vix.middleware.request_id

app.use(request_id.new())
```

An id that a proxy or an upstream service already set is reused, unless `force: true`; a value
that is not 1 to 128 printable ASCII bytes is replaced. The middleware writes the header before
`next`, so a handler reads it through `c.resp.header_custom('X-Request-Id')`, and it survives an
error response. Installed with `app.use`, it covers every request, a 404 included; installed on a
group, only the group's matched routes. `header:` names another header, and `vix.uuidv7` is the
generator the middleware uses if you need ids of your own.

## Panic recovery

A panic in a handler does not reach the transport: the dispatcher catches it, logs it and
renders a 500 through `App.error_handler`, so a nil dereference cannot take the process down.
The log line names the method and the matched route pattern. There is no stack trace to log,
because `recover()` returns only the message.

A group that needs its own answer installs a frame of its own. It runs inside the chain, so it
catches first and **replaces** `App.error_handler` for the routes below it:

```v
fn group_recover(next vix.Handler) vix.Handler {
	return fn [next] (mut c vix.Ctx) ! {
		defer {
			if msg := recover() {
				eprintln('panic on ${c.req.method().str()} ${c.req.route()}: ${msg}')
				c.render_error(vix.fail(status: 500, code: 'internal', message: msg))
			}
		}
		next(mut c)!
	}
}
```

Install it with `g.use(group_recover)` on the group, or `r.use` for the whole application. A
frame installed with `r.use` also sees a 404, a 405 and a limit rejection, because the global
chain wraps the dispatcher. `render_error` clears the response, negotiates the body on `Accept`
and hides the message outside `VIX_ENV=dev`, so the group answers like the framework does.

## Status

Pre-release. The core (routing, middleware, pipelines, `Ctx`, responses, limits, shutdown and
in-process test client) and the `fasthttp` adapter (serializer, file and stream responses,
context reuse, the request arena) are implemented. Middleware, examples and the release are
still open. The plan to `v0.1.0` is in `ROADMAP.md`.

## Documentation

- [`SPECIFICATION.md`](SPECIFICATION.md) — normative architecture decisions and measured facts.
- [`ROADMAP.md`](ROADMAP.md) — phase-by-phase plan and gates.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — the gate, style, tests and commit rules.