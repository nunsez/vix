module vix

import strings
import time
import vix.internal.bytes as vbytes

// RawRequest is the adapter-owned request data borrowed for one request. The
// adapter keeps it on the heap and reuses it across requests, so a handler must
// not retain its slices.
//
// The body is a `BodySource`: the adapter sets `Buffered` when it already holds
// the whole body and `Streaming` when the transport delivers it in chunks, so a
// transport that streams and one that buffers drive the same handler code. The
// dispatcher re-arms `body_taken` for every request, so a reused struct is safe.
@[heap]
pub struct RawRequest {
pub mut:
	method  []u8
	path    []u8
	query   []u8
	headers []u8 // raw header block, "Name: value\r\n" lines
	source  BodySource
	// header_count is the number of lines in `headers`, which the adapter knows
	// from its own parse. Zero means "not supplied" and the dispatcher counts the
	// lines itself, so a hand-built request is still checked.
	header_count int
	// now is the monotonic clock reading the transport took when it began serving
	// this request, in nanoseconds in the epoch of `time.sys_mono_now`. The
	// dispatcher starts the request deadline from it, so a transport that already
	// read the clock once per event does not make the core read it again. Zero
	// means "unknown" and the dispatcher reads the clock itself. It matters only
	// when the application set a `request_timeout`; with no deadline nothing reads
	// the clock.
	now u64
	// conn is the connection the handler may take away from the adapter, or no
	// connection at all. The adapter owns it and overwrites it per request, so a
	// reused `RawRequest` carries it across requests the way it carries the rest
	// of the borrowed data. The interface value costs 16 bytes per worker and
	// nothing per request.
	conn Conn = Conn(unsafe { nil })
	// loop is the serving transport's event loop, opaque to the core. An adapter
	// that owns a reactor fills it once per worker; a protocol plugin that detaches
	// a connection can keep that connection on the loop that served the upgrade
	// instead of moving it to a separate pool.
	loop voidptr = unsafe { nil }
	// scratch is the execution lane's reusable scratch store, owned by the
	// adapter's worker and reused across requests on that lane. The core enters it
	// for one request and leaves it at the end; a request that carries no store
	// gets a temporary one. Handlers read values through `Ctx.scratch[T](key)`.
	scratch &ScratchStore = unsafe { nil }
	// remote_addr is the address the connection was accepted from, as a bare IP
	// literal: no port and no brackets. The core never imports `net`, so the
	// adapter fills it, and what the lookup costs decides how often: an adapter that
	// captures the address when it accepts the connection fills it always, while one
	// that must ask the kernel per request does that only when
	// `Options.trusted_proxy` is set. Empty means "unknown", which is what the
	// in-process client reports unless a test names a peer. The adapter owns the
	// string; an adapter may expose a view into its connection buffer, so it is
	// valid only for the request or connection lifetime and is not copied.
	remote_addr string
	// body_taken records that the body has been handed to the handler. The body
	// is read once, and the flag is what turns a second read into an error instead
	// of an empty one.
	body_taken bool
mut:
	// body_complete records that a streamed body was read to its end, so nothing
	// of it is left on the wire. It is private because only the core sets it; an
	// adapter reads it through `body_drained`.
	body_complete bool
	// body_read is how many bytes of a streamed body were read, across every
	// reader the request handed out. The limit belongs to the body, so a handler
	// that reads a part and an adapter that drains the rest spend one budget.
	body_read i64
	// temp_paths are the files a streamed form spilled to disk. The dispatcher
	// removes them after the handler, so a temp file lives exactly as long as the
	// request that created it.
	temp_paths []string
}

// Request is the input half of a `Ctx`: the borrowed adapter data, the path and
// query parameters, the materialized request headers, the request-scoped state
// and the deadline. A handler reads it through `c.req`, so a call site says which
// side it touches.
pub struct Request {
pub mut:
	params []ParamKV
	// headers is the backing slice of the full request header list. Read it
	// through `headers()`: the accessor materializes the list on the first call,
	// while a direct field read shows whatever an adapter or a test has seeded.
	headers []HeaderKV
	state   []StateKV
mut:
	raw &RawRequest = unsafe { nil }
	// app_ptr is the application the request belongs to. A handler reaches its
	// links through `c.path_for`/`c.url_for` and its own struct through
	// `c.app[T]()`, which reads the user pointer out of the `App`. Storing the
	// `App` instead of the user struct costs the same 8 bytes and gives the
	// request a way back to the router and the base URL.
	app_ptr     &App          = unsafe { nil }
	scratch_ptr &ScratchStore = unsafe { nil } // the active store, see scratch.v
	form_ptr    &Form         = unsafe { nil } // the parsed form, see form.v
	method      Method
	// The flags follow the method so they fill its padding: `Request` is pinned at
	// 264 bytes by ctx_test. `content_type_set` lives on `Response`; the two halves
	// are sized so `Ctx` stays at 440 bytes (E143, E169, E191, E232).
	path_ready    bool
	body_ready    bool
	headers_ready bool
	expired       bool
	route         string
	cached_path   string
	cached_body   string
	deadline      u64 // monotonic nanoseconds, 0 when no deadline was set
}

// Ctx carries one request through the middleware chain. It has two named halves: `req`
// is what the handler reads and `resp` is what it writes. A handler receives
// `mut c Ctx` and reaches the sides as `c.req.query(...)` and `c.resp.text(...)`,
// so the direction of every access is visible at the call site.
//
// A caller that serves many requests — a transport adapter or the in-process test
// client — may hand the context per-worker backing arrays before `serve_into`: set
// `req.params`, `req.headers` and `req.state` to slices it keeps between requests.
// The contract is capacity, not length: the core clears all three before filling
// them, the dispatcher appends the path values and the header accessor appends the
// split list, so a context that starts with grown arrays allocates none of them per
// request. The arrays stay owned by the caller and must not be read while a request
// is in flight.
pub struct Ctx {
pub mut:
	req  Request
	resp Response
}

// reset prepares a reused Ctx for the next request. It resets both halves: the
// request drops its parameters, state, materialized headers, method, route,
// cached copies and active scratch store, and the response drops its header block,
// body and status. The backing arrays are kept, so a reused Ctx stops allocating
// once its slices have grown. `app_ptr` is per-process, not per-request, and
// survives.
pub fn (mut c Ctx) reset() {
	c.req.reset()
	c.resp.reset()
}

// clear_after_response drops every per-request value from a context whose
// response has been serialized while keeping its expiry guard armed. An adapter
// calls it after the response is written so an idle keep-alive connection does
// not retain the previous body, cached request strings, form or borrowed slices.
// The adapter owns the reusable backing arrays and seeds them again before the
// next request.
pub fn (mut c Ctx) clear_after_response() {
	c.req.params = []ParamKV{}
	c.req.headers = []HeaderKV{}
	c.req.state = []StateKV{}
	c.req.raw = unsafe { nil }
	c.req.scratch_ptr = unsafe { nil }
	c.req.form_ptr = unsafe { nil }
	c.req.method = .get
	c.req.route = ''
	c.req.cached_path = ''
	c.req.cached_body = ''
	c.req.path_ready = false
	c.req.body_ready = false
	c.req.headers_ready = false
	c.req.expired = true
	c.req.deadline = 0
	c.resp.headers = []u8{}
	c.resp.body_buf = []u8{}
	c.resp.content_type = ''
	c.resp.body = Text{}
	c.resp.status = 200
	c.resp.content_type_set = false
	c.resp.takeover = .none
	c.resp.committed = 0
}

// reset drops everything scoped to this half: the path parameters, the request
// state, the materialized headers, the method, the matched route, the cached
// copies and the active scratch store, and it re-arms the expiry guard. `app_ptr`
// survives and the adapter owns `raw` and overwrites it per request.
fn (mut c Request) reset() {
	c.params.clear()
	c.state.clear()
	c.headers.clear()
	c.method = .get
	c.route = ''
	c.scratch_ptr = unsafe { nil }
	c.form_ptr = unsafe { nil }
	c.cached_path = ''
	c.cached_body = ''
	c.path_ready = false
	c.body_ready = false
	c.headers_ready = false
	c.expired = false
	c.deadline = 0
}

// missing_param builds the message the strict accessors return for an absent,
// empty or malformed value.
fn missing_param(kind string, name string) string {
	return 'missing or empty ${kind} parameter "${name}"'
}

// check_alive panics when an accessor touches the borrowed request after the
// adapter has reused it. The guard catches a retained `&Ctx`, not a retained
// slice.
fn (c &Request) check_alive(accessor string) {
	if c.expired {
		panic(err_prefix + '${accessor}() called after the request ended; the request data has been reused by the adapter')
	}
}

fn (mut c Request) materialize_headers() {
	if c.headers_ready {
		return
	}
	c.headers_ready = true
	c.headers.clear()
	if isnil(c.raw) {
		return
	}
	split_headers(c.raw.headers, mut c.headers)
}

// remaining returns how much of the request deadline is left, or 0 when the
// request has no deadline or has already passed it. It is what a handler hands to
// a dependency that accepts a timeout; the deadline is monotonic, so a clock
// adjustment cannot extend or shorten the request.
pub fn (c &Request) remaining() time.Duration {
	if c.deadline == 0 {
		return 0
	}
	now := time.sys_mono_now()
	if now >= c.deadline {
		return 0
	}
	return time.Duration(c.deadline - now)
}

// timed_out reports whether the request outlived its deadline. The dispatcher
// renders a timed-out request as a 504, so a handler that returns after the
// deadline has already lost its response; the check is for a handler that wants
// to stop its own work early.
pub fn (c &Request) timed_out() bool {
	return c.deadline != 0 && time.sys_mono_now() >= c.deadline
}

// shorten_deadline narrows the request deadline to `d` from now and returns what
// is left of it. It is what a middleware uses to give its scope a smaller budget
// than the application's: the dispatcher still renders the 504, and
// `remaining()` reports the narrowed value to the handler.
//
// It never extends a deadline. A request whose deadline is already earlier keeps
// it, and an expired request stays expired, so no middleware can grant more time
// than the application allowed. A request with no deadline gets one, and
// `d <= 0` changes nothing.
pub fn (mut r Request) shorten_deadline(d time.Duration) time.Duration {
	if d <= 0 {
		return r.remaining()
	}
	now := time.sys_mono_now()
	if r.deadline != 0 && now >= r.deadline {
		return 0
	}
	candidate := now + u64(d)
	if r.deadline == 0 || candidate < r.deadline {
		r.deadline = candidate
	}
	return time.Duration(r.deadline - now)
}

// query returns the decoded value of a query parameter, or `''` when the
// parameter is absent or has an empty value. Duplicate keys: the first value
// wins. The lookup scans the raw query and allocates nothing when the value
// needs no decoding.
pub fn (c &Request) query(name string) string {
	c.check_alive('query')
	if isnil(c.raw) {
		return ''
	}
	raw := find_query_value(c.raw.query, name) or { return '' }
	return percent_decode(raw.data, raw.len, true)
}

// query_raw returns the first raw, still encoded query value for name, or none
// when it is absent or empty. It allocates nothing.
fn (c &Request) query_raw(name string) ?[]u8 {
	c.check_alive('query_raw')
	if isnil(c.raw) {
		return none
	}
	raw := find_query_value(c.raw.query, name) or { return none }
	if raw.len == 0 {
		return none
	}
	return raw
}

// query_parse_raw returns the raw query value, or the error a missing or empty
// parameter is answered with.
fn (c &Request) query_parse_raw(name string) ![]u8 {
	raw := c.query_raw(name) or { return missing_param_error('query', name) }
	return raw
}

// query_i32 parses a query parameter strictly as a 32-bit integer without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_query`; it is never a silent zero.
pub fn (c &Request) query_i32(name string) !i32 {
	raw := c.query_parse_raw(name)!
	return i32(parse_int_bytes(raw.data, raw.len, 32, true, true) or {
		return invalid_param('query', name, 'an integer')
	})
}

// query_i64 parses a query parameter strictly as a 64-bit integer without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_query`.
pub fn (c &Request) query_i64(name string) !i64 {
	raw := c.query_parse_raw(name)!
	return parse_int_bytes(raw.data, raw.len, 64, true, true) or {
		return invalid_param('query', name, 'a 64-bit integer')
	}
}

// query_string returns the whole raw query, copied. A request without a query
// and a request with an empty query both return `''`.
pub fn (c &Request) query_string() string {
	c.check_alive('query_string')
	if isnil(c.raw) {
		return ''
	}
	return c.raw.query.bytestr()
}

// target returns the request target: the raw path and, when the request carried
// one, the raw query, as they arrived on the wire. It is what a redirect back to
// the same place preserves, so it is not decoded and not normalized.
//
//	login := '/log-in?return_to=' + url_encode(c.req.target())
//
// A request with no query and a request with a bare `?` both give the path
// alone, because an empty query is not a target. A context with no request
// behind it returns `''`.
pub fn (mut c Request) target() string {
	c.check_alive('target')
	path := c.path()
	if path == '' {
		return ''
	}
	query := c.query_string()
	return if query == '' { path } else { '${path}?${query}' }
}

// method returns the request method, resolved once by the dispatcher before the
// chain runs. A context that was never dispatched reports `.get`.
pub fn (c &Request) method() Method {
	c.check_alive('method')
	return c.method
}

// route returns the pattern of the route that matched, such as
// `/api/v1/users/{id}`, or `''` when nothing matched. It is the identity a log
// line or a metric needs: the concrete path has one value per request, the
// pattern has one per route.
pub fn (c &Request) route() string {
	c.check_alive('route')
	return c.route
}

// param returns the decoded value of a path parameter filled by the router, or
// `''` when the parameter is absent.
pub fn (c &Request) param(name string) string {
	c.check_alive('param')
	for p in c.params {
		if p.key == name {
			return percent_decode(p.value.str, p.value.len, false)
		}
	}
	return ''
}

// query_u32 parses a query parameter strictly as a 32-bit unsigned integer
// without decoding or copying the value first. A missing, empty or malformed
// value is a `400 invalid_query`.
pub fn (c &Request) query_u32(name string) !u32 {
	raw := c.query_parse_raw(name)!
	return u32(parse_uint_bytes(raw.data, raw.len, 32, true, true) or {
		return invalid_param('query', name, 'an unsigned integer')
	})
}

// query_u64 parses a query parameter strictly as a 64-bit unsigned integer
// without decoding or copying the value first. A missing, empty or malformed
// value is a `400 invalid_query`.
pub fn (c &Request) query_u64(name string) !u64 {
	raw := c.query_parse_raw(name)!
	return parse_uint_bytes(raw.data, raw.len, 64, true, true) or {
		return invalid_param('query', name, 'a 64-bit unsigned integer')
	}
}

// query_f32 parses a query parameter strictly as a 32-bit float without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_query`.
pub fn (c &Request) query_f32(name string) !f32 {
	raw := c.query_parse_raw(name)!
	return f32(parse_float_bytes(raw.data, raw.len, 32, true, true) or {
		return invalid_param('query', name, 'a number')
	})
}

// query_f64 parses a query parameter strictly as a 64-bit float without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_query`.
pub fn (c &Request) query_f64(name string) !f64 {
	raw := c.query_parse_raw(name)!
	return parse_float_bytes(raw.data, raw.len, 64, true, true) or {
		return invalid_param('query', name, 'a number')
	}
}

// param_raw returns the raw path parameter value for name, or none when it is
// absent. It allocates nothing.
fn (c &Request) param_raw(name string) ?string {
	c.check_alive('param_raw')
	for p in c.params {
		if p.key == name {
			return p.value
		}
	}
	return none
}

// param_value returns the raw path value, or the error a missing or empty
// parameter is answered with.
fn (c &Request) param_value(name string) !string {
	raw := c.param_raw(name) or { return missing_param_error('path', name) }
	if raw.len == 0 {
		return missing_param_error('path', name)
	}
	return raw
}

// param_i32 parses a path parameter strictly as a 32-bit integer without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_path`; it is never a silent zero.
pub fn (c &Request) param_i32(name string) !i32 {
	raw := c.param_value(name)!
	return i32(parse_int_bytes(raw.str, raw.len, 32, true, false) or {
		return invalid_param('path', name, 'an integer')
	})
}

// param_i64 parses a path parameter strictly as a 64-bit integer without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_path`.
pub fn (c &Request) param_i64(name string) !i64 {
	raw := c.param_value(name)!
	return parse_int_bytes(raw.str, raw.len, 64, true, false) or {
		return invalid_param('path', name, 'a 64-bit integer')
	}
}

// param_u32 parses a path parameter strictly as a 32-bit unsigned integer
// without decoding or copying the value first. A missing, empty or malformed
// value is a `400 invalid_path`.
pub fn (c &Request) param_u32(name string) !u32 {
	raw := c.param_value(name)!
	return u32(parse_uint_bytes(raw.str, raw.len, 32, true, false) or {
		return invalid_param('path', name, 'an unsigned integer')
	})
}

// param_u64 parses a path parameter strictly as a 64-bit unsigned integer
// without decoding or copying the value first. A missing, empty or malformed
// value is a `400 invalid_path`.
pub fn (c &Request) param_u64(name string) !u64 {
	raw := c.param_value(name)!
	return parse_uint_bytes(raw.str, raw.len, 64, true, false) or {
		return invalid_param('path', name, 'a 64-bit unsigned integer')
	}
}

// param_f32 parses a path parameter strictly as a 32-bit float without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_path`.
pub fn (c &Request) param_f32(name string) !f32 {
	raw := c.param_value(name)!
	return f32(parse_float_bytes(raw.str, raw.len, 32, true, false) or {
		return invalid_param('path', name, 'a number')
	})
}

// param_f64 parses a path parameter strictly as a 64-bit float without
// decoding or copying the value first. A missing, empty or malformed value is a
// `400 invalid_path`.
pub fn (c &Request) param_f64(name string) !f64 {
	raw := c.param_value(name)!
	return parse_float_bytes(raw.str, raw.len, 64, true, false) or {
		return invalid_param('path', name, 'a number')
	}
}

// header returns the value of a request header by its known name. It is
// `header_custom` with the canonical spelling filled in, so a typo is a compile
// error instead of an empty string. It reads the request: a response header is
// written with `append_header`, `set_header` or `delete_header`.
pub fn (mut c Request) header(name HeaderName) string {
	return c.header_custom(name.str())
}

// header_custom returns the value of a request header for a name that has no
// `HeaderName`, matched case-insensitively, or `''` when the header is absent.
// A repeated header yields the first value. The lookup scans the raw block and
// copies only the matched value, so it does not materialize the full list; once
// `headers()` has built the list, it reads that instead of scanning again.
pub fn (mut c Request) header_custom(name string) string {
	c.check_alive('header_custom')
	if isnil(c.raw) {
		return ''
	}
	if c.headers_ready {
		for h in c.headers {
			if strings.equal_fold(h.key, name) {
				return h.value
			}
		}
		return ''
	}
	value := find_raw_header(c.raw.headers, name) or { return '' }
	return value.bytestr()
}

// headers returns the full request header list, materialized on the first call
// and reused afterwards. It is the only accessor that fills the backing slice;
// until it runs, `header_custom` borrows a single value from the raw block.
// Keys and values are copied, so the result does not alias the raw request
// buffer; `reset` clears the list before the next request.
pub fn (mut c Request) headers() []HeaderKV {
	c.check_alive('headers')
	c.materialize_headers()
	return c.headers
}

// cookie returns the value of a request cookie, or `''` when the cookie is
// absent. Cookie values are not percent-decoded. Use `cookie_opt` when an
// absent cookie and a cookie with an empty value must be told apart.
pub fn (mut c Request) cookie(name string) string {
	return c.cookie_opt(name) or { '' }
}

// cookie_opt returns the value of a request cookie, or `none` when the cookie is
// absent. A cookie with an empty value is `some('')`. Cookie values are not
// percent-decoded.
pub fn (mut c Request) cookie_opt(name string) ?string {
	c.check_alive('cookie_opt')
	raw := c.raw_header('cookie')
	value := find_cookie_bytes(raw, name) or { return none }
	return value.bytestr()
}

// path returns the request path, copied once per request and cached. A context
// with no request behind it, such as a zero value in a unit test, returns `''`.
pub fn (mut c Request) path() string {
	c.check_alive('path')
	if !c.path_ready {
		if isnil(c.raw) {
			return ''
		}
		c.cached_path = c.raw.path.bytestr()
		c.path_ready = true
	}
	return c.cached_path
}

// raw_header returns the value of a request header borrowed from the adapter,
// without the copy header_custom() makes. It takes a string for every name,
// including the ones `HeaderName` covers, because it exists for the headers
// that have no enum value. Matching is ASCII case-insensitive and a repeated
// header yields the first value. The slice is valid only inside the handler: the
// adapter overwrites its buffer on the next request, so read it and do not retain
// it.
pub fn (c &Request) raw_header(name string) []u8 {
	c.check_alive('raw_header')
	if isnil(c.raw) {
		return []u8{}
	}
	return find_raw_header(c.raw.headers, name) or { []u8{} }
}

// client_ip returns the address of the client that sent the request. With no
// trusted proxy configured it is the peer the connection came from, and a
// forwarding header is ignored, because anyone can write one.
//
// A peer that belongs to `Options.trusted_proxy` is a hop of the deployment, so
// the chain it forwarded is the answer: the header is walked from the right, and
// the first address that is not another trusted hop is the client. An
// `X-Forwarded-For` entry that is not an address stops the walk, because the
// left of the chain is what the client wrote. When the chain names only trusted
// hops, `X-Real-IP` answers, and when it names nothing, the peer does.
//
// The answer is `none` only when there is no peer at all — the in-process client
// without `Client.peer` — so a caller that needs a value writes
// `c.req.client_ip() or { 'unknown' }`:
//
//	println('${c.req.method()} ${c.req.path()} from ${c.req.client_ip() or { 'unknown' }}')
//
// The accessor parses the header on every call. A handler that reads it twice
// should keep the first answer. The returned string may be a view of the
// connection's peer address; copy it before retaining it past the request.
pub fn (c &Request) client_ip() ?string {
	c.check_alive('client_ip')
	if isnil(c.raw) {
		return none
	}
	peer := c.raw.remote_addr
	if peer == '' {
		return none
	}
	app := c.app_ptr
	if isnil(app) || !app.trusts(peer) {
		return peer
	}
	if client := forwarded_client(c.raw_header('x-forwarded-for'), app.trusted) {
		return client
	}
	real := vbytes.trim_ows(c.raw_header('x-real-ip')).bytestr()
	if real != '' {
		parse_ip(real) or { return peer }
		return real
	}
	return peer
}

// forwarded_client walks an `X-Forwarded-For` value from the right, which is the
// end the nearest proxy appended, and answers the first address that is not one
// of the deployment's own hops. A value that is not an address ends the walk: the
// entries left of the last one a proxy appended are whatever the client sent.
fn forwarded_client(chain []u8, trusted []TrustedNet) ?string {
	mut end := chain.len
	for end > 0 {
		mut start := end
		for start > 0 && chain[start - 1] != `,` {
			start--
		}
		value := vbytes.trim_ows(chain[start..end]).bytestr()
		end = if start > 0 { start - 1 } else { 0 }
		addr := parse_ip(value) or { return none }
		if !is_trusted(addr, trusted) {
			return value
		}
	}
	return none
}

// is_trusted reports whether an already parsed address belongs to one of the
// networks. It is the compiled-list form of `App.trusts`, for a chain that has
// been parsed once.
fn is_trusted(addr NetAddr, trusted []TrustedNet) bool {
	for net in trusted {
		if net.contains(addr) {
			return true
		}
	}
	return false
}
