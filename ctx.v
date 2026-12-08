module vix

import strconv
import strings
import time

// RawRequest is the adapter-owned request data borrowed for one request. The
// adapter keeps it on the heap and reuses it across requests, so a handler must
// not retain its slices.
@[heap]
pub struct RawRequest {
pub mut:
	method  []u8
	path    []u8
	query   []u8
	headers []u8 // raw header block, "Name: value\r\n" lines
	body    []u8
	// header_count is the number of lines in `headers`, which the adapter knows
	// from its own parse. Zero means "not supplied" and the dispatcher counts the
	// lines itself, so a hand-built request is still checked.
	header_count int
}

// Ctx carries one request through the plug chain. It borrows the request data
// through a private pointer and copies values on access.
pub struct Ctx {
pub mut:
	params  []ParamKV
	headers []HeaderKV
	state   []StateKV
	// resp_headers is the raw response header block, "Name: value\r\n" lines. The
	// adapter owns the buffer and reuses it across requests; the core only appends
	// to it. It is serialized after the chain returns, so a plug may add a header
	// before or after `next`.
	resp_headers []u8
	// The response itself: a handler fills these in through the `Ctx` methods
	// (`status`, `text`, `json`, ...) and the adapter writes them after the chain
	// returns. Keeping the body here, not in a return value, is what makes the
	// response one object and removes a copy per plug.
	status       int = 200
	content_type string
	body         Body
mut:
	raw &RawRequest = unsafe { nil }
	// app_ptr is the application the context belongs to. A handler reaches its
	// links through `c.path_for`/`c.url_for` and its own struct through
	// `c.app[T]()`, which reads the user pointer out of the `App`. Storing the
	// `App` instead of the user struct costs the same 8 bytes and gives the
	// request a way back to the router and the base URL.
	app_ptr    &App = unsafe { nil }
	worker_raw voidptr // leased per request, see worker.v
	method     Method
	// The flags follow the method so they fill its padding: the struct is pinned at
	// 384 bytes by ctx_test, which leaves room for the response header block and
	// keeps the old order — flags after the cached strings — from costing 8 more.
	path_ready       bool
	body_ready       bool
	headers_ready    bool
	expired          bool
	content_type_set bool
	route            string
	cached_path      string
	cached_body      string
	deadline         u64 // monotonic nanoseconds, 0 when no deadline was set
}

// reset prepares a reused Ctx for the next request: it drops the path
// parameters, the request state and the materialized headers, clears the method,
// the matched route, the cached copies and the leased worker slot, and re-arms
// the expiry guard. The backing arrays are kept, so a reused Ctx stops allocating
// once its slices have grown. `app_ptr` is per-process, not per-request, and
// survives; the adapter owns `raw` and overwrites it per request.
pub fn (mut c Ctx) reset() {
	c.params.clear()
	c.state.clear()
	c.headers.clear()
	c.resp_headers.clear()
	c.status = 200
	c.content_type = ''
	c.body = Text{}
	c.content_type_set = false
	c.method = .get
	c.route = ''
	c.worker_raw = unsafe { nil }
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
fn (c &Ctx) check_alive(accessor string) {
	if c.expired {
		panic(err_prefix + '${accessor}() called after the request ended; the request data has been reused by the adapter')
	}
}

fn (mut c Ctx) materialize_headers() {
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
pub fn (c &Ctx) remaining() time.Duration {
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
pub fn (c &Ctx) timed_out() bool {
	return c.deadline != 0 && time.sys_mono_now() >= c.deadline
}

// query returns the decoded value of a query parameter, or `''` when the
// parameter is absent or has an empty value. Duplicate keys: the first value
// wins. The lookup scans the raw query and allocates nothing when the value
// needs no decoding.
pub fn (c &Ctx) query(name string) string {
	if isnil(c.raw) {
		return ''
	}
	raw := find_query_value(c.raw.query, name) or { return '' }
	return percent_decode(raw.data, raw.len, true)
}

// query_int parses a query parameter strictly. A missing, empty or malformed
// value is an error; it is never a silent zero.
pub fn (c &Ctx) query_int(name string) !int {
	s := c.query(name)
	if s == '' {
		return vix_error(missing_param('query', name))
	}
	return int(strconv.parse_int(s, 10, 32)!)
}

// query_string returns the whole raw query, copied. A request without a query
// and a request with an empty query both return `''`.
pub fn (c &Ctx) query_string() string {
	if isnil(c.raw) {
		return ''
	}
	return c.raw.query.bytestr()
}

// method returns the request method, resolved once by the dispatcher before the
// chain runs. A context that was never dispatched reports `.get`.
pub fn (c &Ctx) method() Method {
	return c.method
}

// route returns the pattern of the route that matched, such as
// `/api/v1/users/{id}`, or `''` when nothing matched. It is the identity a log
// line or a metric needs: the concrete path has one value per request, the
// pattern has one per route.
pub fn (c &Ctx) route() string {
	return c.route
}

// param returns the decoded value of a path parameter filled by the router, or
// `''` when the parameter is absent.
pub fn (c &Ctx) param(name string) string {
	for p in c.params {
		if p.key == name {
			return percent_decode(p.value.str, p.value.len, false)
		}
	}
	return ''
}

// param_int parses a path parameter strictly. A missing, empty or malformed
// value is an error; it is never a silent zero.
pub fn (c &Ctx) param_int(name string) !int {
	s := c.param(name)
	if s == '' {
		return vix_error(missing_param('path', name))
	}
	return int(strconv.parse_int(s, 10, 32)!)
}

// param_i64 parses a path parameter strictly as a 64-bit integer.
pub fn (c &Ctx) param_i64(name string) !i64 {
	s := c.param(name)
	if s == '' {
		return vix_error(missing_param('path', name))
	}
	return strconv.parse_int(s, 10, 64)
}

// header returns the value of a request header by its known name. It is
// `header_custom` with the canonical spelling filled in, so a typo is a compile
// error instead of an empty string. It reads the request: a response header is
// written with `append_header`, `set_header` or `delete_header`.
pub fn (mut c Ctx) header(name HeaderName) string {
	return c.header_custom(name.str())
}

// header_custom returns the value of a request header for a name that has no
// `HeaderName`, matched case-insensitively, or `''` when the header is absent.
// A repeated header yields the first value. The raw header block is split into
// `[]HeaderKV` on the first call and reused afterwards.
pub fn (mut c Ctx) header_custom(name string) string {
	if isnil(c.raw) {
		return ''
	}
	c.materialize_headers()
	for h in c.headers {
		if strings.equal_fold(h.key, name) {
			return h.value
		}
	}
	return ''
}

// cookie returns the value of a request cookie, or `''` when the cookie is
// absent. Cookie values are not percent-decoded.
pub fn (mut c Ctx) cookie(name string) string {
	return find_cookie(c.header(.cookie), name) or { '' }
}

// path returns the request path, copied once per request and cached. A context
// with no request behind it, such as a zero value in a unit test, returns `''`.
pub fn (mut c Ctx) path() string {
	if !c.path_ready {
		if isnil(c.raw) {
			return ''
		}
		c.cached_path = c.raw.path.bytestr()
		c.path_ready = true
	}
	return c.cached_path
}

// body_str returns the request body as text, copied once per request and
// cached. A context with no request behind it returns `''`.
pub fn (mut c Ctx) body_str() string {
	if !c.body_ready {
		if isnil(c.raw) {
			return ''
		}
		c.cached_body = c.raw.body.bytestr()
		c.body_ready = true
	}
	return c.cached_body
}

// raw_body returns the request body borrowed from the adapter, without the
// copy body_str() makes. It is valid only inside the handler: the adapter
// overwrites the buffer on the next request, and a retained `[]u8` is not
// caught by the expiry guard, so it silently changes. Prefer body_str().
pub fn (c &Ctx) raw_body() []u8 {
	c.check_alive('raw_body')
	if isnil(c.raw) {
		return []u8{}
	}
	return c.raw.body
}

// raw_header returns the value of a request header borrowed from the adapter,
// without the copy header_custom() makes. It takes a string for every name,
// including the ones `HeaderName` covers, because it exists for the headers
// that have no enum value. Matching is ASCII case-insensitive and a repeated
// header yields the first value. The lifetime rule of raw_body() applies: read
// it inside the handler and do not retain the slice.
pub fn (c &Ctx) raw_header(name string) []u8 {
	c.check_alive('raw_header')
	if isnil(c.raw) {
		return []u8{}
	}
	return find_raw_header(c.raw.headers, name) or { []u8{} }
}
