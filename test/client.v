module test

import io
import json2
import strings
import vix
import vix.internal.heap as vheap

// Client drives an application in process: it builds the request an adapter
// would build, calls `App.serve` and wraps the response. A request costs a
// function call instead of a socket round trip, so this is the layer handler
// tests use; socket tests are left to the adapters.
//
// The client is chainable and resets itself after every response, so one client
// can serve many requests:
//
//	mut c := test.new(app)
//	c.header('Accept', 'application/json').get('/users').status()
//	c.json(user).post('/users').status()
//
// The type is `@[heap]` so the chainable setters can return the receiver: V
// refuses to turn a stack-allocated `mut` receiver into a `&Client`.
@[heap]
pub struct Client {
	app &vix.App
mut:
	// ctx is reused across requests through `App.serve_into`, so the client also
	// exercises `Ctx.reset()`: a leaked field would show up in the next request.
	ctx vix.Ctx
	// raw is reused the way an adapter reuses its request struct, so the client
	// exercises the same reuse discipline and does not allocate a request per
	// send. `serve_into` resets the per-request body marks and `finish` clears the
	// temp paths, so no field survives into the next request.
	raw vix.RawRequest
	// scratch_store is the client's reusable request scratch, entered per request
	// the same way an adapter worker enters its own store.
	scratch_store vix.ScratchStore
	headers       []vix.HeaderKV
	cookies       []string
	payload       []u8
	// stream_chunk is the size of the pieces the body is delivered in when it is
	// sent as a stream. Zero sends the body buffered, which is what an adapter
	// that buffers the whole request does.
	stream_chunk int
	// conn is the connection attached to the next request, or no connection at
	// all. The client drops it after the response, which keeps it for
	// `TestResponse.conn`.
	conn vix.Conn = vix.Conn(unsafe { nil })
	// remote_addr is the peer the next request reports, which is what
	// `Request.client_ip` reads when no proxy is trusted. Empty is "no peer", the
	// state a request that never crossed a socket has.
	remote_addr string
	// jar_enabled turns the cookie jar on; jar holds the cookies it keeps between
	// requests. Both are off and empty by default.
	jar_enabled bool
	jar         []Cookie
}

// new returns a client bound to `app`. The application must have its routes
// registered; the client never runs a server.
pub fn new(app &vix.App) &Client {
	// The client and its scratch store outlive each request, so under -prealloc
	// they live on the ordinary heap instead of the caller's arena.
	mut scope := vheap.begin()
	defer {
		scope.end()
	}
	return &Client{
		app: app
	}
}

// get sends a GET request to `target`, which is a path with an optional query:
// `/users` or `/users?page=2`.
pub fn (mut c Client) get(target string) &TestResponse {
	return c.send(.get, target)
}

// post sends a POST request to `target`. A body set with `json` or `form`
// travels with it.
pub fn (mut c Client) post(target string) &TestResponse {
	return c.send(.post, target)
}

// put sends a PUT request to `target`.
pub fn (mut c Client) put(target string) &TestResponse {
	return c.send(.put, target)
}

// patch sends a PATCH request to `target`.
pub fn (mut c Client) patch(target string) &TestResponse {
	return c.send(.patch, target)
}

// delete sends a DELETE request to `target`.
pub fn (mut c Client) delete(target string) &TestResponse {
	return c.send(.delete, target)
}

// head sends a HEAD request to `target`.
pub fn (mut c Client) head(target string) &TestResponse {
	return c.send(.head, target)
}

// options sends an OPTIONS request to `target`.
pub fn (mut c Client) options(target string) &TestResponse {
	return c.send(.options, target)
}

// header adds a request header to the next request. A repeated name is sent
// twice, exactly as an adapter would receive it.
pub fn (mut c Client) header(name vix.HeaderName, value string) &Client {
	return c.header_custom(name.str(), value)
}

// header_custom is `header` for a name `HeaderName` does not spell.
pub fn (mut c Client) header_custom(name string, value string) &Client {
	c.headers << vix.HeaderKV{
		key:   name
		value: value
	}
	return c
}

// cookie adds one cookie to the next request. Several cookies share one `Cookie`
// header, separated by `; `.
pub fn (mut c Client) cookie(name string, value string) &Client {
	c.cookies << '${name}=${value}'
	return c
}

// body sets a raw request body, replacing one set by `json` or `form`. It is the
// way to send a payload the client does not encode itself.
pub fn (mut c Client) body(data []u8) &Client {
	c.payload = data.clone()
	return c
}

// attach_conn puts `conn` on the next request, so a handler that takes its
// connection over is tested by comparing bytes instead of opening a socket. The
// connection travels with one request; the response keeps it for
// `TestResponse.conn`. A request sent without one has no connection, and a handler
// that takes over is the documented error of `Ctx.takeover`.
pub fn (mut c Client) attach_conn(conn vix.Conn) &Client {
	c.conn = conn
	return c
}

// peer names the address the next request was accepted from, which is what
// `Request.client_ip` answers when no proxy is trusted and what a trusted-proxy
// test compares against `Options.trusted_proxy`. It travels with one request,
// like a header:
//
//	c.peer('10.1.2.3').header_custom('X-Forwarded-For', '203.0.113.7').get('/')
//
// A request sent without one has no peer, so `client_ip` answers `none`.
pub fn (mut c Client) peer(addr string) &Client {
	c.remote_addr = addr
	return c
}

// stream_body delivers the body in pieces of `chunk` bytes instead of one buffer,
// so a handler is checked against a transport that streams: the same body, the
// same dispatch, a different `BodySource`. A non-positive size restores the
// buffered default. It is the only way to exercise the streaming path without a
// socket.
pub fn (mut c Client) stream_body(chunk int) &Client {
	c.stream_chunk = if chunk > 0 { chunk } else { 0 }
	return c
}

// json encodes `body` as the request body and sets the content type. The value
// must be encodable by `json2`.
pub fn (mut c Client) json[T](body T) &Client {
	c.payload = json2.encode(body).bytes()
	c.header(.content_type, 'application/json')
	return c
}

// form encodes `fields` as an `application/x-www-form-urlencoded` body. A field
// name or value is percent-encoded, so a space becomes `%20`, not `+`.
pub fn (mut c Client) form(fields map[string]string) &Client {
	mut sb := strings.new_builder(fields.len * 16)
	mut first := true
	for name, value in fields {
		if !first {
			sb.write_u8(`&`)
		}
		first = false
		write_component(mut sb, name)
		sb.write_u8(`=`)
		write_component(mut sb, value)
	}
	c.payload = sb.str().bytes()
	c.header(.content_type, 'application/x-www-form-urlencoded')
	return c
}

// send builds the request, serves it and resets the per-request state, so the
// next request starts clean.
//
// Under `-prealloc` the call runs in a heap scope: the response and its strings
// are returned to the caller and the cookie jar keeps its own copies, so the
// request cannot be freed as a single arena when it returns. A GC build collects
// those heap allocations; `-gc none` has no collector, so the client is not
// leak-free there, which is acceptable for an in-process test helper.
fn (mut c Client) send(method vix.Method, target string) &TestResponse {
	mut scope := vheap.begin()
	defer {
		scope.end()
	}
	path, query := split_target(target)
	if c.jar_enabled {
		c.add_jar_cookies(path)
	}
	payload := c.payload.clone()
	source := if c.stream_chunk > 0 {
		vix.BodySource(vix.Streaming{
			reader: &ChunkReader{
				data: payload
				size: c.stream_chunk
			}
			length: payload.len
		})
	} else {
		vix.BodySource(vix.Buffered{
			data: payload
		})
	}
	c.raw = vix.RawRequest{
		method:       method.str().bytes()
		path:         path.bytes()
		query:        query.bytes()
		headers:      c.raw_headers()
		source:       source
		header_count: c.header_count()
		conn:         c.conn
		remote_addr:  c.remote_addr
		scratch:      &c.scratch_store
	}
	c.app.serve_into(mut c.ctx, &c.raw)
	response := c.ctx.resp.snapshot()
	headers := c.ctx.resp.headers.clone()
	c.store_response_cookies(headers, path)
	conn := c.conn
	c.headers.clear()
	c.cookies.clear()
	c.payload = []u8{}
	c.stream_chunk = 0
	c.conn = vix.Conn(unsafe { nil })
	c.remote_addr = ''
	return &TestResponse{
		response: response
		headers:  headers
		conn:     conn
	}
}

// header_count returns the number of lines `raw_headers` writes, so the client
// does not make the dispatcher count them again.
fn (c &Client) header_count() int {
	return c.headers.len + if c.cookies.len > 0 { 1 } else { 0 }
}

// raw_headers renders the accumulated headers as the raw block an adapter
// receives, with the cookies joined into one `Cookie` line.
fn (c &Client) raw_headers() []u8 {
	if c.headers.len == 0 && c.cookies.len == 0 {
		return []u8{}
	}
	mut sb := strings.new_builder(c.headers.len * 32)
	for h in c.headers {
		sb.write_string2(h.key, ': ')
		sb.write_string2(h.value, '\r\n')
	}
	if c.cookies.len > 0 {
		sb.write_string('Cookie: ')
		for i, cookie in c.cookies {
			if i > 0 {
				sb.write_string('; ')
			}
			sb.write_string(cookie)
		}
		sb.write_string('\r\n')
	}
	return sb.str().bytes()
}

// ChunkReader is the `io.Reader` of a streamed test body: it hands the payload
// over in pieces of `size` bytes, so a handler that reads a stream is checked
// against a chunk boundary it did not choose.
struct ChunkReader {
mut:
	data []u8
	pos  int
	size int
}

fn (mut r ChunkReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	end := if r.pos + r.size < r.data.len { r.pos + r.size } else { r.data.len }
	n := copy(mut buf, r.data[r.pos..end])
	r.pos += n
	return n
}

const hex_digits = '0123456789ABCDEF'

// split_target separates a path from its query at the first `?`, so a test can
// write the target the way a browser does and the router still sees the raw path
// alone.
fn split_target(target string) (string, string) {
	at := target.index_u8(`?`)
	if at < 0 {
		return target, ''
	}
	return target[..at], target[at + 1..]
}

// write_component percent-encodes everything but the unreserved characters
// straight into `sb`, so a field survives the round trip through a form body
// without an intermediate string.
fn write_component(mut sb strings.Builder, value string) {
	for b in value.bytes() {
		if (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`)
			|| b in [`-`, `_`, `.`, `~`] {
			sb.write_u8(b)
		} else {
			sb.write_u8(`%`)
			sb.write_u8(hex_digits[int(b) >> 4])
			sb.write_u8(hex_digits[int(b) & 0x0f])
		}
	}
}
