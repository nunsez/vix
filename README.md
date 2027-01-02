# vix

A small web framework for V with a dependency-free core.

vix is designed around a few ideas:

- **One context per request.** `Ctx` is the request to read (`c.param`, `c.header`,
  `c.body_str`) and the response to fill (`c.status`, `c.text`, `c.append_header`); a handler
  returns an error, not a response value.
- **Composable core.** A handler is a function, a middleware factory builds a layer that wraps
  a handler, and the middleware chain is composed once at registration, never per request.
- **Data stays private.** `Ctx` borrows the adapter's request behind copying accessors; a
  borrowed slice never leaves the module.
- **Typed routes.** A route enum gives compile-checked names and `url_for` without runtime
  string lookups.
- **Measured, not guessed.** Performance claims live in `SPECIFICATION.md` as measured facts,
  each with the command that produced it.

## Contents

- [Scope](#scope)
- [Install](#install)
- [Quickstart](#quickstart)
- [Methods and HEAD](#methods-and-head)
- [Things that bite](#things-that-bite)
- [Reading a body](#reading-a-body)
- [Writing a response](#writing-a-response)
- [Streaming and server-sent events](#streaming-and-server-sent-events)
- [Long-lived connections](#long-lived-connections)
  - [WebSocket](#websocket)
  - [Hub event streams](#hub-event-streams)
- [Request ids](#request-ids)
- [Logging](#logging)
- [Compression](#compression)
- [Security headers](#security-headers)
- [CORS](#cors)
- [Rate limiting](#rate-limiting)
- [Trailing slashes](#trailing-slashes)
- [Timeouts](#timeouts)
- [Static files](#static-files)
- [Sessions](#sessions)
- [Auth](#auth)
- [Configuration](#configuration)
- [Deployment](#deployment)
  - [The client address](#the-client-address)
- [Background work](#background-work)
- [Errors](#errors)
- [Panic recovery](#panic-recovery)
- [Testing](#testing)
- [Route table](#route-table)
- [Validation](#validation)
- [OpenAPI](#openapi)
- [Utilities](#utilities)
- [Status](#status)
- [Documentation](#documentation)

## Scope

vix is a thin HTTP framework: the core, transports and optional plugins cover request handling,
routing, middleware and long-lived protocols. It does not include an ORM, route generators,
templates, a job queue or an application channel/presence layer. `examples/chat` shows the
channel recipe, and a job queue is a separate library over `vix.pool`. The placement rule is in
`SPECIFICATION.md` (D280).

## Install

V 0.5.3 (`40583ec9e` or newer), and nothing else: the core, `vix.http1` and `vix.http2` import
only the V standard library.

```sh
v install nunsez.vix
```

The package is `nunsez.vix` and the module inside it is `vix`, so the import is the package
path while the symbols keep their short name:

```v ignore
import nunsez.vix

fn main() {
	println(vix.mime_for('app.css'))
}
```

A clone into `~/.vmodules/vix` is imported as `vix` instead: `v.mod` declares
`base_url: 'src'` and `vix/alias.v` resolves `import vix` to the module source root `src/`, so
the import does not depend on the directory name and a worktree or an extracted release tarball
works too. The examples in this repository use that form: there the checkout is the module.

## Quickstart

The import below is `vix`, the checkout form described in *Install*. A package installed with
`v install nunsez.vix` is imported as `import nunsez.vix` instead, while its symbols are still
spelled `vix.`; the rest of the program is the same.

```v
import vix
import vix.http1
import vix.socket_server

struct State {}

fn hello(mut c vix.Ctx) ! {
	c.resp.text('hello from vix')
}

// build returns the whole application, so a test drives the routes the binary serves.
fn build() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
```

`vix.http1` is the framework's own HTTP/1.1 server; `vix.http2` adds HTTP/2 over TLS or h2c.

`main` only adds the transport, so the first test you write exercises the same routes:

```v
import vix.test

fn test_hello() {
	mut c := test.new(build()!)
	assert c.get('/').text() == 'hello from vix'
}
```

`v run .` serves it on `http://127.0.0.1:8080/`; `v test .` runs the test. More programs are in
[`examples/`](examples): a controller-and-group API, a static mount, a third-party middleware,
an upload form, a configuration convention, a session with login and CSRF, authentication,
validation, OpenAPI, and the long-lived protocols — server-sent events, a WebSocket, a chat
room, and two custom protocols on the hub.

## Methods and HEAD

`HEAD` is routed to the `GET` route of the same path unless an explicit `HEAD` route is
registered, and the transport sends the headers of that response with no body. A 405 and the
automatic `OPTIONS` answer list `HEAD` with `GET` in `Allow`. Set `head_to_get: false` in
`Options` to require an explicit `HEAD` route.

## Things that bite

**1. A closure must list its captures.** V has no implicit capture, so a closure that uses a
controller or a dependency writes `fn [users] (mut g vix.Group) !`. A captured pointer is listed
without `mut`: `fn [users]` on `users &Users`. A `mut` capture stores the address of the
variable that holds the pointer, and that frame is gone by the time the handler runs.

**2. A controller needs `@[heap]`.** A bound method value escapes the function that built the
controller, and V refuses that unless the receiver type is heap-allocated:

```v
@[heap]
struct Users {
mut:
	db &Database
}

users := &Users{ db: db }
r.get('/users', users.show)!
```

Without the attribute, register a closure that calls the method:

```v
r.get('/users', fn [users] (mut c vix.Ctx) ! {
	users.show(mut c)!
})!
```

**3. TLS is configured on the transport.** `http1` and `http2` terminate TLS 1.2/1.3 with AEAD
suites when given a certificate and key. See *Deployment* for the options and the proxy path.

## Reading a body

The body is read once, through one of four accessors, and all enforce
`Limits.max_body_size`: a body over the limit is a `413` before the handler sees it.

- `form` parses an `application/x-www-form-urlencoded` or `multipart/form-data` body into a
  `Form` and caches it. Use it for a form, whether it carries a file or not.
- `body_str` returns the whole body as a string. Use it for a payload that is not a form.
- `body_bytes` returns the whole body as bytes. A buffered body is a view of the adapter
  buffer without a copy; a streamed body is read into one request-owned buffer.
- `body_reader` returns a concrete `BodyReader` (an `io.Reader`). Use it for a body consumed
  as it arrives.
- `json` decodes a JSON body into `T` without the copy
  `json2.decode[T](c.req.body_str()!)` makes: a buffered body is decoded from a view of the
  adapter's buffer, and a malformed one is the framework's `400`, not a `500`.

```v
fn echo(mut c vix.Ctx) ! {
	c.resp.text(c.req.body_str()!)
}

fn signup(mut c vix.Ctx) ! {
	form := c.req.form()!
	name := form.value('name') or { '' }
	avatar := form.file('avatar') or {
		c.resp.text('hello ${name}')
		return
	}
	avatar.save('uploads')!
	c.resp.text('hello ${name}, ${avatar.file_name}')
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
never two, and `json` and `form` count as a read. `Form.value` returns `?string`, so a missing
field and an empty one are different answers; `Form.file` returns the upload as a `Part`, so
`save` and `bytes` work. A handler that needs the parts in wire order instead of by name uses
`c.req.multipart()`; [`examples/upload`](examples/upload/main.v) is a working form with a
field and a file saved to the temp directory.

For a JSON document whose shape is not known at compile time, `vix.jsondoc` is the standard
dynamic JSON document module: it parses the body into a `Doc`, where `Value.kind`, `len`,
`at`, `key`, `value` read it, `Value.swap` changes an array in place, and `Doc.encode`
writes it back. Numbers keep the exact text they arrived in, so `1` stays an integer and
`1.0` stays a fraction. The document owns its values, so the input bytes may be reused after
`parse`. The module is optional: the root does not import it.

```v
import vix.jsondoc

fn reorder(mut c vix.Ctx) ! {
	body := c.req.body_str() or { '' }
	mut doc := jsondoc.parse(body.bytes()) or {
		c.resp.status(400)
		c.resp.text('invalid JSON')
		return
	}
	mut root := doc.root()
	if root.kind() == .array && root.len() > 1 {
		root.swap(0, root.len() - 1)
	}
	c.resp.text(doc.encode())
}
```

A `Doc` keeps its buffers between parses. Register one with `App.scratch` and reuse it per
request with `doc.parse(body.bytes())`; `doc.encode_append(mut c.resp.body_buf)` writes the
answer into the response's reusable buffer, and `Doc.reset` clears the document while keeping
the buffers. Once the capacities have grown, parsing and encoding allocate nothing.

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

**Limitation.** Both transports buffer the whole request body before the handler runs, so
`body_reader` reads from that buffer and saves no memory yet. There is no streaming transport;
`body_bytes` returns a buffered body without a copy, and `body_str` is the accessor to use when
the handler needs text. The spill path exists for one: with either transport a form is always
buffered, so its parts are views and no temp file is created.

## Writing a response

`c.resp.text` and `c.resp.html` take a string or any value with `str() string`, call its
`str()` and the adapter writes the result in one copy. `c.resp.bytes_view(data)` borrows
request-scoped bytes instead of copying them: the transport sends the head and body with one
scatter-gather write and copies the remainder into its own buffer if the write is partial or
would block. The bytes must stay valid until the response is serialized (use request-scoped
bytes such as `c.req.body_bytes()`). For JSON and for a large page built
per request, the body can be written into the response's reusable byte buffer instead:

```v
fn page(mut c vix.Ctx) ! {
	c.resp.html_bytes(fn [items] (mut out []u8) ! {
		render_page(mut out, items)
	})!
}
```

`c.resp.json(value)` uses the same buffer (`json2.encode_append`), so a JSON response builds no
intermediate body string; `c.resp.bytes(fn (mut out []u8) ! { ... })!` is the generic form when
the content type is set another way. A reused context and `kit.Worker` keep the buffer, and the
adapter copies the finished bytes into the connection buffer, so `Content-Length`, `HEAD` and
compression still see a whole body. `c.resp.snapshot()` and the in-process client see it as
`Text`. A body under 256 bytes still fits `text`/`html`; a ready string is already one copy.

## Streaming and server-sent events

`c.resp.stream` writes a body after the headers are sent, and `c.resp.sse_events` answers an
`EventSource` connection:

```v
import vix

fn ticks(mut c vix.Ctx) ! {
	c.resp.sse_events(fn (mut s vix.SSESender) ! {
		for i in 1 .. 4 {
			s.send(vix.SSEEvent{
				event: 'tick'
				data:  '${i}'
			})!
			s.comment('ping')!
		}
	})!
}
```

`SSESender` frames each event: a payload with a line break in it is written as several `data:`
lines, and a line break in `id` or `event` is removed, so a value cannot inject a field. `retry`
is an optional number of milliseconds, `0` included; a negative one is an error. `comment` writes
the `: ping` line a proxy needs to keep a quiet connection open. A producer that needs the raw
bytes uses `c.resp.sse` and writes one whole event per `write`.

**Limitation.** The producer runs inside the handler, so an open stream holds one worker for its
whole life, and a few long-lived streams can starve the rest of the application. A connection that
must outlive the request belongs to a runtime of its own — see the next section.

## Long-lived connections

Three runtimes can keep a connection open, and the choice is a cost decision:

| runtime | what one connection costs | use it for |
| --- | --- | --- |
| inline `Stream` (`c.resp.stream`, `c.resp.sse_events`) | one worker for the whole body (D85) | a finite body, or a handful of subscribers |
| `vix.rt` (`rt.serve` on a detached connection) | one OS thread and about 36 KB of resident set with the default `vix.ThreadExecutor` (E161) | up to a few hundred connections, or a protocol that blocks per connection |
| `vix.hub` (`app.hub()`, `hub.attach`) | about 4.5 KB per idle connection (E162) | thousands of idle connections: WebSocket, SSE, a protocol of your own |

The hub's numbers: 10 000 connections on one loop deliver 20 000 events/s at 66 % of one core
with a publish p99 of 235 µs (E163), and 1 000 SSE subscribers cost 20.5 µs at p99 to enqueue
one event (E168). At those counts a thread per connection is a resident stack per connection and
a thread the collector stops for every collection. `app.hub()` creates a pool with one loop per
available CPU by default and resizes it to the configured worker count when the app runs; pass
`app.hub(hub.HubOpts{workers: 1})` to keep a single loop. With `http1` the pool's loops are the
HTTP workers too, so WebSockets share the same event loops as requests instead of adding a
second set of threads. `ws.new(on_message: ...)` keeps a connection on the worker that served
its upgrade; `ws.new_on(loop, on_message: ...)` attaches to a pool the application owns
instead. Both take the fields of `ws.WsHandler` as named arguments.
`ws.broadcast(loop, topic, text)` fans out to every loop in the pool.
`src/plugin/ws` bounds each message by the handler's `max_message` and bounds the fragments held by
one route on a loop to 64 MiB, closing a connection with 1013 when the shared budget is exceeded.

`examples/echo` and `examples/binary` are two protocols on `hub.attach` with no plugin: a line
protocol and a length-prefixed binary one. Both take the connection, write the switch head
themselves and hand the socket to the loop — the same three steps `src/plugin/ws` and `src/plugin/sse`
take:

```v
fn handler(mut c vix.Ctx) ! {
	mut conn := c.detach()!
	conn.write(head) or { return }
	if conn is hub.Conn {
		hub_conn := conn as hub.Conn
		state.loop.post(fn [hub_conn] (mut h hub.Hub) {
			h.attach(hub_conn, hub.Handler{
				on_data: fn (mut cl hub.Client, data []u8) {
					cl.write(data) or {}
				}
			}) or {}
		})
	}
}
```

No client library is needed to try one. The client sends its first command only after the
switch head: the bytes the transport has already read belong to the HTTP request and do not
survive the detach, so a client that pipelines them loses them.

```sh
v -o bin/echo run examples/echo &
{ printf 'GET /echo HTTP/1.1\r\nHost: x\r\n\r\n'; sleep 1; printf 'PING\nECHO hi\nQUIT\n'; sleep 1; } | nc 127.0.0.1 8080
```

A protocol bounds its own messages: the hub bounds the queued output (`max_pending_bytes`), not
the bytes a handler reassembles, so a line or a frame without a limit is an unbounded buffer in
your code. Both examples close the connection past their limit, and both are covered by a socket
test.

### WebSocket

`vix.plugin.ws` implements RFC 6455 over the hub. `ws.new` keeps the connection on the serving
worker; `ws.new_on(loop, ...)` names a pool the application owns:

```v
import vix.plugin.ws

r.get('/ws', ws.new(
	on_open:    fn (mut w ws.Ws) { w.write_text('hello') or {} }
	on_message: fn (mut w ws.Ws, msg ws.WsMessage) {
		if msg.text {
			w.write_text_bytes(msg.data) or {}
		} else {
			w.write_binary(msg.data) or {}
		}
	}
	on_close:   fn (mut w ws.Ws) { /* ... */ }
	protocols:  ['chat']
	check_origin: fn (origin string) bool { return origin == 'https://app.example.com' }
))!
```

Every callback runs on the hub loop and must not block. `max_message` bounds one message (16 KiB
by default), `idle_timeout` closes a quiet connection with 1001, `protocols` negotiates a
subprotocol, `check_origin` refuses an unwanted origin with 403, and `capture_request` copies the
handshake request into `w.request` for callbacks that need it. `ws.broadcast(loop, topic, text)`
frames one message for every subscriber of a topic. See
[`examples/ws`](examples/ws/main.v).

### Hub event streams

`vix.plugin.sse` turns a detached connection into an event stream owned by the hub, so the
request worker is free immediately:

```v
import time
import vix.plugin.sse

r.get('/events', fn [state] (mut c vix.Ctx) ! {
	mut conn := c.detach()!
	mut events := sse.attach(state.loop, conn,
		topics:    ['news']
		heartbeat: 15 * time.second
		retry:     3000
	)!
	events.send(vix.SSEEvent{
		event: 'hello'
		data:  'connected'
	})!
})!
```

`send` and `comment` are thread-safe. `heartbeat` writes a comment only when the stream was
idle, and `retry` asks the browser for a reconnect delay in milliseconds. A publish through
`loop.publish(topic, bytes)` fans out to every subscriber. See
[`examples/sse`](examples/sse/main.v).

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

## Logging

`vix.middleware.logger` reports one entry per request. The default sink writes a single text line
to stderr; `logger.log_json` writes one JSON object with a fixed schema, and a custom `LogSink`
can feed a collector or count instead:

```v
import os
import vix.middleware.logger

app.use(logger.new()) // text to stderr
// app.use(logger.new(sink: logger.log_json, out: os.stdout()))
```

`LogEntry` carries the method, concrete path, matched route pattern, status, duration, request
id, client address, body length and error. The route pattern is the stable key for a metric; the
path has one value per request. The middleware reads the request id from the response header
first and the request header second, and never generates one. A panic is logged as a 500 and
re-panicked, so the framework still renders its own 500. Installed with `app.use`, the logger
sees a 404, a 405 and a limit rejection too.

## Compression

`vix.middleware.gzip` compresses an in-memory response (`Text` or `Bytes`) on every request
when the client accepts gzip, sets `Content-Encoding: gzip`, and adds `Vary: Accept-Encoding`
to a compressible response. A body under 256 bytes, a file or stream body, and a response that
already carries `Content-Encoding` are left alone. The middleware honours q-values, so
`gzip;q=0` refuses compression and `*` grants it. The framework passes the application to the
middleware factory at registration, and `gzip.new()` registers a reusable compressor per request
slot through `App.scratch`; `level:` selects the DEFLATE level from 0 to 9 and defaults to 4:

```v
import vix.middleware.gzip

app := vix.new(&State{})
app.use(gzip.new())
```

## Security headers

`vix.middleware.security_headers` writes `X-Content-Type-Options: nosniff`,
`X-Frame-Options: DENY` and `Referrer-Policy: strict-origin-when-cross-origin` before the handler
runs, so a handler error and a 404 keep them. Content-Security-Policy, Permissions-Policy and
HSTS are opt-in; HSTS belongs on a TLS deployment:

```v
import vix.middleware.security_headers

app.use(security_headers.new(
	content_security_policy: "default-src 'self'"
	hsts_max_age:            31536000
	hsts_include_subdomains: true
))
```

Pass `frame_options: ''`, `referrer_policy: ''` or `content_type_options: false` to omit a
default header. A control character in a configured value fails at startup.

## CORS

`vix.middleware.cors` grants cross-origin requests and answers preflights before the router:

```v
import vix.middleware.cors

app.use(cors.new(
	origins:     ['https://app.example.com']
	credentials: true
))
```

`origins` defaults to `['*']`; `*` cannot be combined with `credentials` or explicit origins.
`methods`, `headers`, `expose_headers`, `credentials` and `max_age` are configurable, and a
preflight for a method or header outside the lists is left to the router without CORS headers.
Install it with `app.use` so preflights and 404s are covered; on a group it sees only the group's
matched routes.

## Rate limiting

`vix.middleware.rate_limit` is a fixed-window limiter per key. The default key is the client
address (`Request.client_ip`), so behind a proxy configure `Options.trusted_proxy` or pass `key:`
to bucket by token:

```v
import time
import vix.middleware.rate_limit

app.use(rate_limit.new(limit: 60, window: time.minute))
```

Every answer carries `RateLimit-Limit`, `RateLimit-Remaining` and `RateLimit-Reset`; a request
over the limit gets a 429 `rate_limited` with `Retry-After` and never reaches the handler.
`max_keys` (default 10 000) bounds the map: expired entries are removed first and the entry
closest to its reset is evicted next. The window is fixed, not sliding.

## Trailing slashes

`vix.middleware.trailing_slash` redirects `/users/` to `/users` with a `308` and keeps the query
string; `/` is never redirected. Install it with `app.use` so it runs before the router:

```v
import vix.middleware.trailing_slash

app.use(trailing_slash.new())
```

`mode: .add` appends the slash instead, and `status:` accepts 301, 302, 307 or 308. The
middleware normalizes every origin-form path it covers, so use `.add` if your routes end with a
slash. A path that is not origin-form (`//...` or a backslash) falls through to the router, so
`Location` never becomes a network-path reference.

## Timeouts

`vix.middleware.timeout` narrows the request deadline for a scope. A handler cannot be
interrupted, so the deadline does not kill it: the dispatcher replaces a response built after the
deadline with a 504 `request_timeout`, and a handler can stop early by checking
`c.req.timed_out()` or passing `c.req.remaining()` to a dependency.

```v
import time
import vix.middleware.timeout

app.use(timeout.new(duration: 2 * time.second))
```

`duration` must be positive. An application-wide `Limits.request_timeout` is configured in
`Options`, and the middleware never widens it. On a group the deadline covers only the group's
matched routes.

## Static files

`vix.plugin.assets` serves a directory as `vix.File` bodies, so the adapter uses sendfile and
handles `Range`, `If-None-Match` and `HEAD`:

```v
import vix.plugin.assets

app.routes(fn (mut r vix.Router) ! {
	assets.mount(mut r, '/assets', root: 'public', max_age: 3600)!
})!
```

`mount` registers `GET` and `HEAD` on `/assets/{*path}` and indexes the tree at startup
(`scan: .auto` becomes `.on` for `mount` and `.off` for `handler`). Use `assets.handler` with
`r.get('/{*path}', ...)` when a single-page application needs a fallback, and `scan: .off` for a
directory that changes while the process runs. `index` serves a directory (`index.html` by
default; empty disables it), `skip_hidden` refuses dot segments, `precompressed` serves sidecars
such as `.gz`/`.zst` without CPU, and `encoders` supplies optional on-the-fly codings. A missing
file is a 404; a directory without a trailing slash redirects to the slashed form. See
[`examples/static`](examples/static/main.v).

## Sessions

A session is the data one client carries between requests. The middleware loads it from the
request cookie, hands it to the handler through `session.current`, and writes the cookie back
only when the handler changed something:

```v
import vix.middleware.session

store := session.CookieStore.new(secret: os.getenv('SESSION_SECRET'))!
app.use(session.new(store))

fn login(mut c vix.Ctx) ! {
	mut s := session.current(c)!
	s.set('user_id', '42')
	s.rotate() // a new identity, so a pre-login session id cannot be reused
	c.resp.redirect(c.path_for(Route.dashboard, {})!)!
}

fn dashboard(mut c vix.Ctx) ! {
	s := session.current(c)!
	c.resp.text('user ${s.get_or('user_id', 'anonymous')}')
}
```

`CookieStore` signs the whole payload with HMAC-SHA256 and puts it in the cookie: the client can
read it, so it holds identifiers, not secrets. `MemoryStore` keeps the data in the process and
sends only an id — 128 random bits, because the id is the whole credential — and it is the store
for a test and for one process that may lose its sessions on restart. Both reject a value they
did not write, and a forged or expired cookie starts a new session instead of failing the request.
A response that read or started a session carries `Vary: Cookie`, so a shared cache keeps it to
the client it was built for.

`Opts.secure` defaults to `true`, so a development server on plain HTTP passes `secure: false`.
`rotate()` is what a login and a logout call: the store issues a new identity and the one the
request carried stops working, which is what makes the rotation mean something. A session that
changes during a request that fails is not saved, because the error renderer replaces the response.
Rotating `SESSION_SECRET` does not log everyone out: pass the old keys as
`previous_secrets: ['...']` and they verify until the cookies they signed expire.

`vix.middleware.csrf` protects the unsafe methods with a token bound to that session. A handler
that renders a form writes the token into a hidden field; a client that posts JSON sends it in
the header:

```v
import vix.middleware.csrf

app.use(session.new(store))
app.use(csrf.new())

// <input type="hidden" name="_csrf_token" value="${csrf.token(c)}">
// fetch('/change', {method: 'POST', headers: {'X-CSRF-Token': token}})
```

A POST, PUT, PATCH or DELETE without the session's token is a `403` with the code `csrf`, and a
chain that installs `csrf.new()` without `session.new()` answers with a 500 that names the
missing middleware instead of passing every request.

## Auth

`vix.middleware.auth` is the pattern and not a user table: the application owns its users and
supplies a loader, and the framework owns the link between a session id and the value that loader
returns.

```v
import vix.middleware.auth

app.use(auth.new[User](fn [db] (id string) !&User {
	return db.find_user(id)!
}))
app.use(auth.require[User]()) // 401 for every request without a loaded user

fn login_submit(mut c vix.Ctx) ! {
	// ... check the password
	auth.login(mut c, user.id)! // records the id and rotates the session
	c.resp.redirect('/dashboard')!
}

fn dashboard(mut c vix.Ctx) ! {
	user := auth.user[User](c) or { return vix.fail(status: 401, code: 'unauthorized') }
	c.resp.html('<h1>Hello, ${user.name}</h1>')
}
```

`auth.login` also drops the CSRF token, so a token handed out before the login does not survive it.
`auth.id(c)` answers before the loader has run, `auth.logout(mut c)` drops the id and rotates, and
`auth.require[T]()` checks the loaded value rather than the session, so a handler behind it can
rely on `auth.user`. A loader that fails — a deleted user, an unavailable store — leaves the
request anonymous, logs the line and does not touch the session, so a transient failure cannot log
a client out. [`examples/auth`](examples/auth/main.v) is the whole flow: a form with a CSRF token,
a password check, a guarded page and a logout.

## Configuration

There is no config module and no config file: the application writes one function that returns
`vix.Options`, and `main` calls it before it starts.

```v
fn config() !vix.Options {
	opts := vix.Options{}.from_env()! // VIX_ENV, VIX_BASE_URL, VIX_WORKERS, VIX_SHUTDOWN_TIMEOUT
	return opts
}

fn main() {
	app := vix.new(&State{})
	app.configure(config()!)
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
```

The environment fills what the code leaves unset, a value written in code wins over the
environment, and a required secret is read with an error that names it, so a missing one stops the
process at startup instead of at the first request that needs it. The listener address is not an
application setting: it is passed to the transport constructor (`listen: [...]` for `http1` and
`http2`). A test calls the same function through
the `build` it already uses, so a broken deployment fails the same way in both. See
[`examples/config`](examples/config/main.v).

`Options` also carries `limits` (body and header budgets plus an application-wide
`request_timeout`), `multipart` (upload threshold and temp directory), `trusted_proxy`,
`head_to_get`, `body_buffer_max` and `workers`. The defaults are 4 MiB bodies, 100 headers in a
64 KiB block and no request deadline; a zero field means the default, except
`request_timeout`, where zero is off. Set only the fields you change.

## Deployment

`http1` and `http2` terminate TLS themselves when `tls` (`socket_server.TlsConfig`) carries a
certificate and key. TLS 1.2 and 1.3 with AEAD suites only; the ALPN preference list defaults to
`http/1.1` for `http1` and `['h2', 'http/1.1']` for a TLS-enabled `http2`, and a client that
offers no ALPN is accepted. `listen` takes one or more `socket_server.Address` values:
`socket_server.tcp(host, port)` and `socket_server.unix(path)`. A Unix listener reports its path
from `bound_addr()`, removes the path on shutdown, and replaces a stale socket only with
`unlink_existing: true`. The certificate and key are loaded once at startup (no runtime reload,
session tickets disabled).
`takeover`, `detach`, `rt.serve`, WebSocket and SSE work over TLS. The default build uses
bundled mbedTLS, with kTLS for TLS 1.3 on Linux when the kernel supports it and the mbedTLS
fallback otherwise. Building with `-d vix_openssl` selects the system OpenSSL backend instead
(TLS 1.2/1.3, AEAD suites, the same ALPN and certificate contract); the benchmark entry uses
that backend and links `libssl3`.

```v
app := vix.new(&State{})
app.routes(fn (mut r vix.Router) ! {
	r.get('/hello', hello)!
})!
plain := http1.new(listen: [socket_server.tcp('', 8080)])
tls := http1.new(
	listen: [socket_server.tcp('', 8081)]
	tls: socket_server.TlsConfig{
		cert: '/certs/server.crt'
		key:  '/certs/server.key'
	}
)
app.run(plain, tls)!
```

A reverse proxy is still an option for adding compression or terminating TLS in front of
`http1`. Caddy is the shortest path — three lines get a certificate, HTTP/2 and WebSocket
passthrough:

```
example.com {
	reverse_proxy 127.0.0.1:8080
}
```

nginx needs three settings a default server block gets wrong: the HTTP version and the upgrade
headers for a long-lived connection, and buffering off for an event stream.

```nginx
location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_buffering off;          # an event stream is not a document
    proxy_read_timeout 1h;        # a quiet stream is not a dead one
    client_max_body_size 4m;      # match Limits.max_body_size, or a 413 comes from nginx
}
```

`proxy_buffering off` is belt and braces: `vix` already writes `X-Accel-Buffering: no` on every
event stream, and nginx honours it.

### The client address

A forwarding header is what the client says about itself until the deployment says otherwise. Name
the networks the requests arrive through, and `client_ip` reads the chain they forwarded; a peer
outside the list is the client, and its headers are ignored.

```v
app.configure(trusted_proxy: ['10.0.0.0/8', '::1/128'])

app.routes(fn (mut r vix.Router) ! {
	r.get('/whoami', fn (mut c vix.Ctx) ! {
		c.resp.text(c.req.client_ip() or { 'unknown' })
	})!
})!
```

`client_ip` answers the peer, the first hop of `X-Forwarded-For` that is not one of the named
networks, `X-Real-IP`, or `none` when the request never crossed a socket. A malformed CIDR fails
`run` at startup. The list has no environment variable: which proxies are trusted is a decision
about the deployment, and a typo in a variable would trust the wrong network.

One setting completes the picture: `base_url` is what `url_for` puts in front of a path, because
the framework cannot derive the public scheme from a request that arrived over plain HTTP. A
`Secure` cookie needs no setting of its own — the browser sees the proxy's HTTPS, and `Opts.secure`
is already on by default.

## Background work

A handler that waits on a slow call blocks a worker of the adapter for the whole call. The
application owns a bounded worker pool for that work, and the request answers as soon as the job
is queued:

```v
workers := app.pool(workers: 8)!

app.routes(fn [workers] (mut r vix.Router) ! {
	r.post('/signup', fn [workers] (mut c vix.Ctx) ! {
		id := c.req.form()!.value('id') or { '' }
		workers.submit(fn [db, id] () ! {
			db.send_welcome(id)!
		}) or { return vix.fail(status: 503, code: 'busy') }
		c.resp.status(202)
		c.resp.text('queued')
	})!
})!
```

`submit` never waits: a full queue is an error, which is the backpressure — answer 503, or drop the
job, but do not grow the process. A job that panics or returns an error is logged and the worker
takes the next one. `App.stop` closes the pool after the transport has drained its own requests, inside the same
`shutdown_timeout`, and reports a job that outlives the deadline instead of waiting for it. A
handler that starts a shutdown calls `App.request_stop()` instead of `App.stop()`: `stop()` waits
for the transport to drain the requests it owns, including the handler that called it, while
`request_stop()` starts the shutdown on a goroutine of its own and returns immediately. Direct
in-process `serve` calls are owned by their caller and are not drained by `stop`. There is no handle to await: a job
reports back through a channel of its own or through the hub.

## Errors

A handler returns an error; `vix.fail` builds an `HttpError` with a status, a machine-readable
code and a message:

```v
fn show(mut c vix.Ctx) ! {
	user := find(c.req.param('id')) or {
		return vix.fail(status: 404, code: 'user_not_found', message: 'no such user')
	}
	c.resp.json(user)
}
```

`HttpError` carries `status`, `code`, `kind` (`client` below 500, `server` from 500), `message`,
an optional `allow` and structured `fields`. The renderer negotiates the body on `Accept`: HTML
for browsers, `application/problem+json` for JSON clients, plain text otherwise. In `VIX_ENV=dev`
the message is shown and an HTML error page adds the method, target, route pattern and request
id; outside dev only the status and code reach the client. Any other error becomes a
`500 internal` and is logged. `App.error_handler` replaces the renderer for the whole app and can
call `c.render_error(err)` to keep the standard body; `App.on_status` observes every response,
and `App.on_panic` observes a recovered panic.

## Panic recovery

A panic in a handler does not reach the transport: the dispatcher catches it, logs it and
renders a 500 through `App.error_handler`, so a nil dereference cannot take the process down.
The log line names the method and the matched route pattern. There is no stack trace to log,
because `recover()` returns only the message.

In `VIX_ENV=dev` the HTML error page carries what the log line does — the method, the target,
the matched route pattern and the request id the response carries — and a 404 lists the three
registered patterns the path was closest to. Request headers are not on it, and a 5xx page says
that a stack trace is not available instead of showing a truncated one. Outside dev the page is
the status and the code, nothing more.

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

Install it with `g.use(group_recover)` on the group, or `app.use(group_recover)` for the whole
application. A frame installed with `app.use` also sees a 404, a 405 and a limit rejection,
because the global chain wraps the dispatcher. `render_error` clears the response, negotiates
the body on `Accept` and hides the message outside `VIX_ENV=dev`, so the group answers like the
framework does.

## Testing

`vix.test` drives an application in process, so handler tests need no socket:

```v
import vix.test

fn test_users() {
	mut c := test.new(build()!)
	r := c.header(.accept, 'application/json').get('/users')
	assert r.status() == 200, r.text()
	users := r.json[[]User]()!
	assert users.len == 2
}
```

The client is chainable (`get`, `post`, `put`, `patch`, `delete`, `head`, `options`), sends
headers, cookies, JSON or form bodies, and can stream a body in chunks, attach a connection for
takeover handlers, or name the peer address for `client_ip`. `TestResponse` exposes `status`,
`text`, `body`, `raw`, headers (`header`, `header_values`), `json[T]`, `stream`, `conn` and
`cookies`; `cookie_jar(true)` keeps `Set-Cookie` values across requests and `set_cookie` seeds a
logged-in client. A test exercises the same `build()` the binary serves, so split bootstrap into
`build` and a thin `main`.

## Route table

`app.route_table()` returns every registered route in registration order: the method, the
pattern as registered (a group prefix is already baked in), the name and whether the pattern
carries a parameter. It is a read-only snapshot, so a route listing is a loop in your own
project — a tool shipped by `vix` could not import the application that owns the routes:

```v
// routes.vsh — run with `v routes.vsh`
import myapp

fn main() {
	app := myapp.build() or { panic(err) }
	for r in app.route_table() {
		println(r.str())
	}
}
```

```
GET     /health
POST    /users
GET     /users/{id}  users.Route.show
```

The same table is what a dev-mode 404 hint and a document generator read; neither reaches into
the router.

## Validation

`vix.plugin.validate` binds and validates DTOs from JSON, query strings and forms. Rules are
attributes on the struct, so the same schema feeds OpenAPI:

```v
import vix.plugin.validate as v

struct CreateUser {
	username string @[v.Required; v.MinLen(3); v.MaxLen(32); v.Custom('username')]
	email    string @[v.Required; v.Email]
	age      int    @[v.Min(13); v.Max(120)]
}

fn create(mut c vix.Ctx) ! {
	user := v.bind_json[CreateUser](mut c)!
	c.resp.status(201)
	c.resp.json(user)
}
```

Built-in rules are `Required`, `Min`, `Max`, `MinLen`, `MaxLen`, `Email`, `UUID`, `URL`,
`Pattern`, repeatable `OneOf`, `Custom`, `SameAs` and repeatable
`RequiredIf(field:, value:)`. A failure is a `422 validation_failed` problem document with
structured `fields`, or a `500 invalid_schema` for a malformed rule such as an invalid `Pattern`;
malformed JSON stays `400 invalid_json`. `bind_query`, `bind_form`, `json`, `query`, `form` and
`validate` have the same `Set` and free-function forms. A `Set` holds application
`CustomValidator`s and an optional `MessageResolver` through `new_set(validators)` and
`with_messages(resolver)`, so there is no global state. See
[`examples/validate`](examples/validate/main.v).

## OpenAPI

`vix.plugin.openapi` turns the validation schemas and the route table into one OpenAPI 3.1
JSON document. Routes stay clean; each operation is described by a generator function in
one place, bound to a route name, and the built `Document` is served from an ordinary route.
[`examples/openapi`](examples/openapi/main.v) is the complete example.

```v
fn list_users_doc(mut doc openapi.Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:  'List users'
		tags:     ['users']
		query:    openapi.query[ListUsersQuery]()
		responses: [
			openapi.response[[]User](),
			openapi.response[Problem](status: 400),
		]
	)!
}

fn create_user_doc(mut doc openapi.Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:  'Create a user'
		requests: [
			openapi.request[CreateUser](),
			openapi.form[CreateUser](),
		]
		responses: [
			openapi.response[User](status: 201),
			openapi.response[Problem](status: 422),
		]
	)!
}

mut doc := openapi.new(app, title: 'Users API', version: '1.0.0')
doc.schema[CreateUser](
	description: 'New user payload'
	fields:      [
		openapi.field('username', description: 'Display name', example: 'ada'),
		openapi.field('email', description: 'Primary email', example: 'ada@example.com'),
	]
)!
doc.generate(Route.list_users, list_users_doc)!
doc.generate(Route.create_user, create_user_doc)!
doc.generate(Route.show_user, show_user_doc)!
state.document = doc.build()!
// inside a route handler:
state.document.write(mut c)!
```

`generate` resolves enum members and non-empty string route names through `route_for`, so
grouped routes keep their full prefix; `generate_at(method, path, generator)` does the same
for anonymous routes using the exact full method and pattern. `skip`/`skip_at` exclude
intentionally undocumented routes, and `DocOpts.allow_undocumented` relaxes coverage. A
generator must add exactly one operation for its route; a failing generator is rolled back
and `build` fails at boot on missing or stale routes, duplicate operation ids or conflicting
request/response variants.

The document supports info/contact/license, servers with variables (defaulting to the app's
`base_url` when no servers are passed), tags, external docs, security schemes (apiKey, HTTP,
OAuth2 flows, OpenID Connect, mutualTLS) and requirements, query/path/header/cookie
parameters, multiple request media types with `request[B]`/`form[B]`/`multipart[B]`, response
variants with integer, `default` and `2XX`-style status keys, response headers, and
`response[Empty]` for bodyless responses. Validation attributes (`Required`, `Min`/`Max`,
`MinLen`/`MaxLen`, `Email`, `UUID`, `URL`, `Pattern`, `OneOf`) become JSON Schema keywords;
optional non-required fields are nullable, nested DTOs are hoisted into
`components.schemas`, `RequiredIf` becomes standard `if`/`then` `allOf`, and `Custom`/`SameAs`
stay `x-vix-*` extensions. `doc.schema[T]` adds or overrides documentation metadata
(`description`, `example`, `format`, binary files and more) without duplicating validation
constraints. Output is JSON only; callbacks, webhooks and links are out of scope.

## Utilities

- `vix.mime_for(path)` returns the media type for a file extension, or
  `application/octet-stream`.
- `vix.url` has pure helpers for percent-decoding a path, checking a local redirect target
  (`local_path`) and encoding a URL component.
- `vix.uuidv7` generates time-ordered UUIDv7 ids (`uuidv7.new()!.next()`) without global state.

## Status

`0.6.0`. The core (routing, groups and pipelines, middleware, `Ctx`, responses, the request
body, limits, shutdown and the in-process test client), the framework's own `http1` HTTP/1.1
server with native TLS, HTTP/2, and the `http1`/`http2` transports (serializer, file and stream
responses), the middleware packages (logger, request ids, CORS, timeout, session, CSRF, auth,
gzip, security headers, rate limit, trailing slashes), the `vix.jsondoc` document module, the
`assets` plugin for static files, the `validate` plugin for attribute-based DTOs, the `openapi`
plugin for schema-driven API documents, the worker pool and the long-lived-connection runtimes
(`vix.rt`, `vix.hub` with its multi-loop pool and the `ws` and `sse` plugins) are implemented,
and every example builds. `CHANGELOG.md` records the release; the constraints that matter are in
*Things that bite*, and the scope and known gaps are in `SPECIFICATION.md` (D280, D281).

## Documentation

- [`SPECIFICATION.md`](SPECIFICATION.md) — normative architecture decisions and measured facts.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — the gate, the style, the tests and the commits.
- [`CHANGELOG.md`](CHANGELOG.md) — what each release contains.
- [`SECURITY.md`](SECURITY.md) — supported versions and how to report a vulnerability.
