module fast

import fasthttp
import net
import strconv
import sync
import time
import vix
import vix.adapter.kit
import vix.url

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
	lock             sync.Mutex
	handle           fasthttp.ServerHandle
	timeout          time.Duration
	started          bool
	running          bool
	stopping         bool
	shutdown_started bool
	endpoint         &Endpoint = unsafe { nil }
}

// new returns a fasthttp adapter. The transport is configured by the address and
// the limits the application resolved before `run`, so the constructor takes no
// arguments.
pub fn new() &Fast {
	return &Fast{}
}

// Endpoint is what the adapter hands `fasthttp` as `user_data`: the application a
// request handler needs to reach. A plain function pointer cannot capture, so
// this pointer is the only way to reach it.
@[heap]
struct Endpoint {
	app &vix.App
	// resolve_peer turns the per-request peer lookup on. It is off unless the
	// deployment named a trusted proxy, because the lookup is a `getpeername`
	// syscall and `Request.client_ip` is the only reader of its answer.
	resolve_peer    bool
	body_buffer_max int
}

// Worker is the per-worker scratch of the adapter. `fasthttp` calls `make_state`
// once per worker thread and passes the result to every request that worker
// serves, so one `RawRequest` is reused instead of allocated per request.
@[heap]
struct Worker {
mut:
	raw vix.RawRequest
	// scratch is the request scratch the kit owns — the response header block, the
	// three request slices and the file-path buffer — so the adapter only
	// decides when to seed and store it.
	scratch kit.Worker
	// conn is the wrapper the current request hands a handler that takes the
	// connection away. It is reused across requests while the connection stays
	// with the adapter; a request that takes the connection drops it, so the next
	// request on this worker allocates a fresh one.
	conn &ConnWrap = unsafe { nil }
	// date is the worker's `Date` header cache, refreshed from the system clock
	// once per request and copied into every response this worker writes.
	date kit.DateCache
	// configured is set after the application options are copied into the
	// scratch on the first request, because fasthttp creates the worker before
	// the adapter sees the options.
	configured bool
}

// ConnWrap is the connection a handler takes away from the adapter. It wraps the
// client descriptor in a `net.TcpConn` that stays non-blocking and carries the
// read and write timeouts of a taken connection. Its `close` shuts the socket
// down before it closes it, so a read blocked on another thread returns.
@[heap]
struct ConnWrap {
mut:
	conn net.TcpConn
}

fn (mut c ConnWrap) read(mut buf []u8) !int {
	return c.conn.read(mut buf)
}

fn (mut c ConnWrap) write(data []u8) !int {
	return c.conn.write(data)
}

fn (mut c ConnWrap) close() ! {
	return c.conn.close()
}

// fd returns the descriptor the hub watches when a handler attaches the
// connection to a reactor. The hub owns the socket from then on and closes it
// through `close`, which keeps the shutdown-then-close semantics above.
fn (c &ConnWrap) fd() int {
	return c.conn.handle
}

fn (mut c ConnWrap) set_read_timeout(d time.Duration) {
	c.conn.set_read_timeout(d)
}

fn (mut c ConnWrap) set_write_timeout(d time.Duration) {
	c.conn.set_write_timeout(d)
}

// attach points the wrapper at the client descriptor of the request. The worker
// reuses one wrapper for every request it serves, so a normal request allocates
// nothing here; a request that takes the connection drops the wrapper and the next
// request gets a fresh one. The `net.TcpConn` is rebuilt only when the descriptor
// changes, so a keep-alive connection does not pay a syscall per request.
fn (mut c ConnWrap) attach(fd int) {
	if c.conn.handle != fd {
		c.conn = conn_from(fd)
	}
}

// conn_for returns the connection of the request, or no connection when the
// request carries no socket: a decoded request in a test has descriptor 0. The
// wrapper lives on the worker, so the mapping adds no allocation to the hot path.
fn (mut w Worker) conn_for(fd int) vix.Conn {
	if fd <= 0 {
		return vix.Conn(unsafe { nil })
	}
	if isnil(w.conn) {
		w.conn = &ConnWrap{}
	}
	w.conn.attach(fd)
	return w.conn
}

// make_worker is the `make_state` hook of `fasthttp`: it runs once per worker
// thread and allocates the scratch that worker reuses.
fn make_worker() voidptr {
	return voidptr(&Worker{})
}

// peer_addr returns the address the connection was accepted from, as a bare IP
// literal: the core compares it against `Options.trusted_proxy`. `getpeername` is
// a syscall, so the adapter makes it only when a trusted proxy is configured.
//
// `net` renders the address with its port — `1.2.3.4:1234`, `2001:db8::1:1234`,
// and a link-local one as `[fe80::1%3]:1234` — so the port is cut off here and not
// in the core, because the core never imports `net`. The zone of a link-local
// address is dropped with it: a proxy is named by a routable address.
fn peer_addr(fd int) string {
	if fd <= 0 {
		return ''
	}
	addr := net.peer_addr_from_socket_handle(fd) or { return '' }
	rendered := addr.str()
	if rendered.starts_with('[') {
		end := rendered.index_u8(`]`)
		if end < 0 {
			return ''
		}
		bracketed := rendered[1..end]
		zone := bracketed.index_u8(`%`)
		return if zone > 0 { bracketed[..zone] } else { bracketed }
	}
	// The port is always last, so the last colon separates it from the literal.
	colon := rendered.last_index_u8(`:`)
	if colon < 0 {
		return ''
	}
	return rendered[..colon]
}

// run builds the fasthttp server from the resolved options and blocks until it
// stops. The application reaches the request handler through `user_data`, because
// a fasthttp handler is a plain function and cannot capture a pointer.
//
// A `-prealloc` build is refused on the kqueue backend, which hands the append
// handler a fresh output buffer per request and opens no request scope, so that
// buffer is never reclaimed. A default build or the Linux backend is unaffected.
fn (mut f Fast) run(app &vix.App, opts vix.Options) ! {
	$if prealloc {
		$if macos || freebsd || openbsd || netbsd {
			return error('vix/fast: -prealloc needs a persistent per-connection write buffer, which the kqueue backend does not have; build without -prealloc on this platform')
		}
	}
	host, port := parse_addr(opts.addr)!
	endpoint := &Endpoint{
		app:             app
		resolve_peer:    opts.trusted_proxy.len > 0
		body_buffer_max: opts.body_buffer_max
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
	if f.stopping {
		f.lock.unlock()
		return
	}
	f.handle = handle
	f.timeout = opts.shutdown_timeout
	f.started = true
	f.lock.unlock()
	defer {
		f.lock.lock()
		f.running = false
		f.started = false
		f.lock.unlock()
	}
	mut done := chan string{}
	spawn fn [server, done] () {
		mut message := ''
		server.run() or { message = err.msg() }
		done <- message
	}()
	// Wait until the server is accepting or has returned with an error. A
	// shutdown that arrived while the server was still binding is remembered in
	// `stopping` and applied once the server is actually running.
	mut running := false
	for !running {
		mut message := ''
		if done.try_pop(mut message) == .success {
			if message != '' {
				return error(message)
			}
			return
		}
		if handle.wait_till_running(max_retries: 1, retry_period_ms: 1) or { -1 } >= 0 {
			running = true
		}
	}
	f.lock.lock()
	f.running = true
	stopping := f.stopping
	f.lock.unlock()
	if stopping {
		f.request_shutdown() or {}
	}
	message := <-done
	if message != '' {
		return error(message)
	}
}

// request_shutdown records a shutdown request and, once the server is running,
// stops it. A request that arrives before `run` reaches the transport is kept and
// applied by `run`, so a stop racing with startup cannot be lost.
fn (mut f Fast) request_shutdown() ! {
	f.lock.lock()
	f.stopping = true
	if !f.running || f.shutdown_started {
		f.lock.unlock()
		return
	}
	f.shutdown_started = true
	handle := f.handle
	timeout := f.timeout
	f.lock.unlock()
	return handle.shutdown(timeout: timeout)
}

// shutdown stops accepting connections and waits for the in-flight requests,
// bounded by the shutdown timeout the application resolved. A shutdown before
// `run` reached the transport is remembered so `run` does not start after it.
fn (mut f Fast) shutdown() ! {
	return f.request_shutdown()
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
// normal heap instead of in the scope that is about to be freed.
fn handle_request(req fasthttp.HttpRequest, mut out []u8, worker voidptr, mut ctl fasthttp.ResponseControl) fasthttp.Step {
	endpoint := unsafe { &Endpoint(req.user_data) }
	mut w := unsafe { &Worker(worker) }
	if !w.configured {
		w.scratch.configure(kit.WorkerOpts{
			body_buffer_max: endpoint.body_buffer_max
		})
		w.configured = true
	}
	date := w.date.refresh()
	conn := w.conn_for(req.client_conn_fd)
	// The mapping allocates nothing — it borrows the transport's bytes and decodes a
	// chunked body in place — so it runs before the arena opens, which keeps the
	// rejection below on the normal heap.
	map_request(mut w.raw, req, conn) or {
		mut bad := vix.Ctx{}
		bad.resp.status = 400
		bad.resp.text('malformed chunked request body')
		kit.write_response_dated(mut out, &bad, w.raw.method, date)
		return .done
	}
	arena := kit.arena_begin()
	// The peer lookup allocates the string `net` renders, so it runs inside the arena:
	// under `-prealloc` an allocation outside the scope is never reclaimed, and a
	// per-request leak is the one thing the arena exists to prevent.
	if endpoint.resolve_peer {
		w.raw.remote_addr = peer_addr(req.client_conn_fd)
	}
	mut ctx := vix.Ctx{}
	// The header block and the request slices come from the worker, so a fresh
	// context allocates neither. Under `-prealloc` the kit seeds nothing, because
	// an array grown inside the scope dies with the request.
	w.scratch.seed(mut ctx)
	endpoint.app.serve_into(mut ctx, &w.raw)
	w.scratch.store(&ctx)
	// The address lives in the arena, so the reused request drops it before the
	// scope is freed and the next request starts from a clean field.
	w.raw.remote_addr = ''
	served := &ctx
	mode := served.resp.takeover_mode()
	if mode != .none {
		// The handler wrote the response itself, so the adapter writes nothing: the
		// connection buffer stays empty and the serializer never runs. A takeover
		// ends the connection, which the reactor closes once this handler returns; a
		// detach hands it to whoever the handler chose, so the reactor gives the
		// descriptor up and the worker must not reuse the wrapper. The arena is freed
		// in both modes, so a detached handler has to copy anything it keeps.
		kit.arena_leave(arena)
		ctl.takeover_mode = if mode == .detach { .manual } else { .reusable }
		ctl.should_close = mode == .takeover
		// The wrapper does not survive the request in either mode: a detached handler
		// owns it, and a takeover leaves a descriptor the reactor closes and the OS may
		// hand to a new connection, which must not inherit the wrapper's state.
		w.conn = unsafe { nil }
		w.raw.conn = vix.Conn(unsafe { nil })
		kit.arena_free_after(arena)
		return .done
	}
	match served.resp.body {
		vix.File {
			// The reactor opens the file after this function returns, so a path that
			// lives in the arena is copied into the worker buffer before the scope is
			// freed.
			kit.arena_leave(arena)
			path := w.scratch.stable_path(arena, served.resp.body.path)
			write_file(mut out, served, &w.raw, mut ctl, path, date)
			if ctl.takeover_mode != .none {
				w.conn = unsafe { nil }
				w.raw.conn = vix.Conn(unsafe { nil })
			}
			kit.arena_free_after(arena)
		}
		vix.Stream {
			// The writer leaves the arena itself when it appends a head to the
			// connection buffer and keeps it current while a takeover producer runs,
			// so the producer's allocations are freed with the request.
			write_stream(mut out, served, w.raw.method, req, mut ctl, arena, date)
			if ctl.takeover_mode != .none {
				w.conn = unsafe { nil }
				w.raw.conn = vix.Conn(unsafe { nil })
			}
			kit.arena_end(arena)
		}
		vix.Text, vix.Bytes {
			kit.arena_leave(arena)
			kit.write_response_dated(mut out, served, w.raw.method, date)
			kit.arena_free_after(arena)
		}
	}
	return .done
}

// map_request points the raw request at the bytes fasthttp already parsed. Every
// field is a subslice of `req.buffer`: no header, body or path byte is copied,
// and the slices stay valid for the duration of the handler call. A chunked body
// arrives with its framing still in place, because the transport frames the
// request without decoding it; `dechunk` removes it in place, so the handler sees
// the body the client sent. The chunked path is behind two cheap checks — the
// body must end with the terminator's empty line and the header block must
// declare the coding — so a request with a plain body pays four byte comparisons
// and no scan. The connection the handler may take is attached to the raw
// request; `conn` is nil for a request that has no socket.
fn map_request(mut raw vix.RawRequest, req fasthttp.HttpRequest, conn vix.Conn) ! {
	buf := req.buffer
	raw.conn = conn
	// The peer address belongs to the connection, not to the request, so it is
	// cleared here and filled by the caller that turned the lookup on.
	raw.remote_addr = ''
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
	mut body := borrowed(buf, req.body)
	if body.len >= 4 && chunked_tail(body) && chunked_request(raw.headers) {
		length := dechunk(mut body)!
		body = body[..length]
	}
	// The transport buffers the whole body before the handler runs, so the body is
	// a `Buffered` source and nothing is allocated to describe it.
	raw.source = vix.Buffered{
		data: body
	}
	// fasthttp exposes the header block but not its line count, so the adapter
	// leaves `header_count` at zero and the dispatcher counts the block itself.
	// Duplicating the scan here would not make it cheaper, only harder to keep in
	// one place.
	raw.header_count = 0
}

// chunked_tail reports whether the body ends with the empty line that terminates
// a chunked body: the last chunk is always followed by a trailer section, which
// ends with CRLF CRLF. It is the cheap pre-filter of the chunked path, so a body
// that cannot be chunked skips the header scan — four byte comparisons instead of
// a scan of the whole header block.
@[inline]
fn chunked_tail(body []u8) bool {
	if body.len < 4 {
		return false
	}
	last := body.len - 1
	return body[last - 3] == `\r` && body[last - 2] == `\n` && body[last - 1] == `\r`
		&& body[last] == `\n`
}

// chunked_request reports whether the raw header block declares a chunked body.
// The transport rejects a transfer-encoded request whose final coding is not
// chunked, so the presence of the header is the whole test. It runs only for a
// body that already passed the tail check, and it allocates nothing.
fn chunked_request(headers []u8) bool {
	mut at := 0
	for at < headers.len {
		end := line_end(headers, at)
		colon := index_byte(headers[at..end], `:`)
		if colon > 0 && ci_eq(headers[at..at + colon], 'transfer-encoding') {
			return true
		}
		at = end + 1
	}
	return false
}

// dechunk removes the chunk framing of a request body in place and returns the
// length of the decoded body. Decoding in place is what makes it free: the
// decoded bytes are never longer than the encoded ones, so the write position
// never overtakes the read position and no buffer is allocated. The body is the
// transport's own read buffer, which nothing else reads for the rest of the
// request.
fn dechunk(mut body []u8) !int {
	mut read := 0
	mut write := 0
	for {
		size, data := chunk_size(body, read)!
		if size == 0 {
			// The trailers after the last chunk belong to no handler, so they are
			// dropped with the framing.
			return write
		}
		// The ranges always overlap, because a chunk is written at or before where it
		// was read, so the copy is a memmove and not a memcpy.
		if write != data {
			unsafe { vmemmove(&u8(body.data) + write, &u8(body.data) + data, size) }
		}
		write += size
		read = data + size
		if read + 1 >= body.len || body[read] != `\r` || body[read + 1] != `\n` {
			return error('chunk without a trailing CRLF')
		}
		read += 2
	}
}

// chunk_size reads the size line of one chunk at `at` and returns the size and
// the offset of its data. The line is hexadecimal digits, an optional chunk
// extension and a CRLF; a size larger than the body itself is a malformed
// request, not a length to allocate for.
fn chunk_size(body []u8, at int) !(int, int) {
	mut size := u64(0)
	limit := u64(body.len)
	mut pos := at
	for pos < body.len {
		digit := url.hex_val(body[pos])
		if digit == 255 {
			break
		}
		d := u64(digit)
		if limit < d || size > (limit - d) / 16 {
			return error('chunk size exceeds the body')
		}
		size = size * 16 + d
		pos++
	}
	if pos == at {
		return error('missing chunk size')
	}
	for pos < body.len && body[pos] != `\r` {
		pos++
	}
	if pos + 1 >= body.len || body[pos + 1] != `\n` {
		return error('chunk size without a CRLF')
	}
	data := pos + 2
	if size > u64(body.len - data) {
		return error('chunk size exceeds the body')
	}
	return int(size), data
}

// line_end returns the offset of the `\n` that ends the line starting at `from`,
// or the length of `raw` when the last line has none.
@[inline]
fn line_end(raw []u8, from int) int {
	for i in from .. raw.len {
		if raw[i] == `\n` {
			return i
		}
	}
	return raw.len
}

// ci_eq compares ASCII bytes with a name case-insensitively, without allocating
// the string a lower-cased comparison would need.
fn ci_eq(raw []u8, name string) bool {
	if raw.len != name.len {
		return false
	}
	for i in 0 .. raw.len {
		c := raw[i]
		lowered := if c >= `A` && c <= `Z` { c + 32 } else { c }
		if lowered != name[i] {
			return false
		}
	}
	return true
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
