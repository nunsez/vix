module fast

import fasthttp
import net
import strconv
import sync
import time
import vix

const err_prefix = 'vix/fast: '

// Fast serves a `vix.App` over `fasthttp`. It is a `vix.Server`: pass it to
// `App.run`, which resolves the deployment settings and hands them here.
//
//	app.listen(':8080').run(fast.new())!
//
// The adapter owns the transport, so it is constructed separately from the
// application settings; `App.listen` and `App.configure` decide the address and
// the limits.
@[heap]
pub struct Fast {
mut:
	lock     sync.Mutex
	handle   fasthttp.ServerHandle
	timeout  time.Duration
	started  bool
	endpoint &Endpoint = unsafe { nil }
}

// new returns a fasthttp adapter. The transport is configured by the address and
// the limits the application resolved before `run`, so the constructor takes no
// arguments.
pub fn new() &Fast {
	return &Fast{}
}

// Endpoint is what the adapter hands `fasthttp` as `user_data`: the application
// plus the settings a handler needs on the request path. A plain function pointer
// cannot capture, so this pointer is the only way to reach both.
@[heap]
struct Endpoint {
	app       &vix.App
	reuse_ctx bool
}

// Worker is the per-worker scratch of the adapter. `fasthttp` calls `make_state`
// once per worker thread and passes the result to every request that worker
// serves, so one `RawRequest` is reused instead of allocated per request. `ctx`
// is the context `reuse_ctx` reuses; it stays unused when the arena owns the
// request.
@[heap]
struct Worker {
mut:
	raw      vix.RawRequest
	ctx      vix.Ctx
	path_buf []u8 // stable copy of an arena-owned file path, reused per worker
}

// make_worker is the `make_state` hook of `fasthttp`: it runs once per worker
// thread and allocates the scratch that worker reuses.
fn make_worker() voidptr {
	return voidptr(&Worker{})
}

// run builds the fasthttp server from the resolved options and blocks until it
// stops. The application reaches the request handler through `user_data`, because
// a fasthttp handler is a plain function and cannot capture a pointer.
fn (mut f Fast) run(app &vix.App, opts vix.Options) ! {
	host, port := parse_addr(opts.addr)!
	endpoint := &Endpoint{
		app:       app
		reuse_ctx: opts.reuse_ctx or { false }
	}
	f.endpoint = endpoint
	config := fasthttp.ServerConfig{
		host:                    host
		port:                    port
		family:                  family_of(host)
		max_request_buffer_size: opts.limits.max_header_size
		max_request_body_size:   int(opts.limits.max_body_size)
		append_handler:          handle_request
		make_state:              make_worker
		user_data:               voidptr(endpoint)
	}
	mut server := fasthttp.new_server(config)!
	handle := server.handle()
	f.lock.lock()
	f.handle = handle
	f.timeout = opts.shutdown_timeout
	f.started = true
	f.lock.unlock()
	server.run()!
}

// shutdown stops accepting connections and waits for the in-flight requests,
// bounded by the shutdown timeout the application resolved. A shutdown before
// `run` reached the transport has nothing to stop and returns.
fn (mut f Fast) shutdown() ! {
	f.lock.lock()
	started := f.started
	handle := f.handle
	timeout := f.timeout
	f.lock.unlock()
	if !started {
		return
	}
	return handle.shutdown(timeout: timeout)
}

// handle_request is the fasthttp append handler: it maps the request into a
// reused `RawRequest`, serves it through the application and writes the response
// into the connection's output buffer. A `File` and a `Stream` body need the
// response control and the connection, so each has its own writer.
//
// Under `-prealloc` the whole request runs inside one `prealloc_scope` arena: the
// context, the params, the materialized headers and the encoded body come from a
// bump pointer and are freed together after the response is written. The arena is
// left before the response is serialized, so the connection buffer grows on the
// normal heap instead of in the scope that is about to be freed. A reused `Ctx`
// would keep pointers into the freed scope, so `reuse_ctx` applies only to a
// build without the arena, where one `Ctx` per worker replaces one allocation per
// request.
fn handle_request(req fasthttp.HttpRequest, mut out []u8, worker voidptr, mut ctl fasthttp.ResponseControl) fasthttp.Step {
	endpoint := unsafe { &Endpoint(req.user_data) }
	w := unsafe { &Worker(worker) }
	arena := arena_begin()
	map_request(mut w.raw, req)
	mut response := vix.Response{}
	if endpoint.reuse_ctx && !arena_active() {
		response = endpoint.app.serve_into(mut w.ctx, &w.raw)
	} else {
		mut ctx := vix.Ctx{}
		response = endpoint.app.serve_into(mut ctx, &w.raw)
	}
	match response.body {
		vix.File {
			// The reactor opens the file after this function returns, so a path that
			// lives in the arena is copied into the worker buffer before the scope is
			// freed.
			arena_leave(arena)
			path := stable_path(mut w.path_buf, arena, response.body.path)
			write_file(mut out, response, w.raw.method, mut ctl, path)
			arena_free_after(arena)
		}
		vix.Stream {
			// The writer leaves the arena itself when it appends a head to the
			// connection buffer and keeps it current while a takeover producer runs,
			// so the producer's allocations are freed with the request.
			write_stream(mut out, response, w.raw.method, req, mut ctl, arena)
			arena_end(arena)
		}
		vix.Text {
			arena_leave(arena)
			write_response(mut out, response, w.raw.method)
			arena_free_after(arena)
		}
	}
	return .done
}

// arena_begin opens the per-request bump arena. It compiles to nothing without
// `-prealloc`, so a default build has no scope to open or free.
@[inline]
fn arena_begin() voidptr {
	$if prealloc {
		return unsafe { prealloc_scope_begin() }
	}
	return unsafe { nil }
}

// arena_active reports whether the current build opens a request arena, which is
// what makes a reused context unsafe: its slices would point into a freed scope.
@[inline]
fn arena_active() bool {
	$if prealloc {
		return true
	}
	return false
}

// arena_leave detaches the scope from the current thread without freeing it, so
// the data stays readable while the response is serialized on the normal heap.
@[inline]
fn arena_leave(arena voidptr) {
	$if prealloc {
		if !isnil(arena) {
			unsafe { prealloc_scope_leave(arena) }
		}
	}
}

// arena_free_after frees a scope that was already left. It is safe to call from
// any thread and does nothing without `-prealloc`.
@[inline]
fn arena_free_after(arena voidptr) {
	$if prealloc {
		if !isnil(arena) {
			unsafe { prealloc_scope_free_after(arena) }
		}
	}
}

// arena_end frees a scope that may be either current or already left. It is what
// the stream path uses, because the writer decides when it has to leave.
@[inline]
fn arena_end(arena voidptr) {
	$if prealloc {
		if !isnil(arena) {
			unsafe { prealloc_scope_end(arena) }
		}
	}
}

// stable_path returns `s` when it does not live in the request arena, and a copy
// in the worker's reusable buffer when it does. Only the file path needs it: it
// is the one response part the adapter reads after the handler returns, and the
// arena is freed before the reactor opens the file. The buffer belongs to the
// worker, so the copy costs one growth per worker and no allocation per request.
fn stable_path(mut buf []u8, arena voidptr, s string) string {
	$if prealloc {
		if s != '' && !isnil(arena)
			&& unsafe { prealloc_scope_owns(arena, voidptr(s.str)) } {
			buf.clear()
			unsafe { buf.push_many(s.str, s.len) }
			return unsafe { tos(buf.data, buf.len) }
		}
	}
	return s
}

// map_request points the raw request at the bytes fasthttp already parsed. Every
// field is a subslice of `req.buffer`: no header, body or path byte is copied,
// and the slices stay valid for the duration of the handler call.
fn map_request(mut raw vix.RawRequest, req fasthttp.HttpRequest) {
	buf := req.buffer
	raw.method = borrowed(buf, req.method)
	target := borrowed(buf, req.path)
	at := index_byte(target, `?`)
	if at < 0 {
		raw.path = target
		raw.query = []u8{}
	} else {
		raw.path = target[..at]
		raw.query = target[at + 1..]
	}
	raw.headers = borrowed(buf, req.header_fields)
	raw.body = borrowed(buf, req.body)
	// fasthttp exposes the header block but not its line count, so the adapter
	// leaves `header_count` at zero and the dispatcher counts the block itself.
	// Duplicating the scan here would not make it cheaper, only harder to keep in
	// one place.
	raw.header_count = 0
}

// index_byte returns the offset of `b` in `raw`, or -1 when it is absent. The
// loop is by index: an element-wise `for b in raw` over `[]u8` is an order of
// magnitude slower on V 0.5.3.
fn index_byte(raw []u8, b u8) int {
	for i in 0 .. raw.len {
		if raw[i] == b {
			return i
		}
	}
	return -1
}

// borrowed returns the bytes a fasthttp slice names, without copying them.
@[inline]
fn borrowed(buf []u8, s fasthttp.Slice) []u8 {
	if s.len <= 0 {
		return []u8{}
	}
	return buf[s.start..s.start + s.len]
}

// parse_addr splits a listen address into a host and a port. An empty host is the
// wildcard bind, `[::1]:8080` is an IPv6 literal, and a port that does not parse
// or is out of range is an error rather than a silent default. It does not use
// `net.split_address`, which parses the port with `string.int()` and so accepts
// `8080x` as 8080 (E11).
fn parse_addr(addr string) !(string, int) {
	if addr == '' {
		return error('${err_prefix}no listen address; call App.listen or set VIX_ADDR')
	}
	mut host := ''
	mut port_text := ''
	if addr.starts_with('[') {
		end := addr.index(']') or {
			return error('${err_prefix}cannot parse listen address "${addr}"')
		}
		host = addr[1..end]
		rest := addr[end + 1..]
		if !rest.starts_with(':') {
			return error('${err_prefix}cannot parse listen address "${addr}"')
		}
		port_text = rest[1..]
	} else {
		at := addr.last_index(':') or {
			return error('${err_prefix}cannot parse listen address "${addr}"')
		}
		host = addr[..at]
		port_text = addr[at + 1..]
	}
	port := strconv.parse_int(port_text, 10, 32) or {
		return error('${err_prefix}cannot parse the port of "${addr}"')
	}
	if port <= 0 || port > 65535 {
		return error('${err_prefix}the port of "${addr}" is out of range')
	}
	return host, port
}

// family_of picks the address family of a host: a literal with a colon is IPv6,
// everything else — including the empty wildcard host — is IPv4.
fn family_of(host string) net.AddrFamily {
	return if host.contains(':') { .ip6 } else { .ip }
}
