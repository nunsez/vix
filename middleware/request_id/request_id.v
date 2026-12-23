module request_id

import vix
import vix.uuidv7

// RequestIdOpts configures the request id middleware. Every field has a default,
// so `new()` is the common call and a caller names only the fields it changes.
@[params]
pub struct RequestIdOpts {
pub:
	// header is the request and the response header that carries the id. It is
	// read from the request first and written to the response, so a proxy that
	// sets it and an application that reads it agree on one name.
	header string = 'X-Request-Id'
	// force makes the middleware ignore an id the client sent and generate a new
	// one for every request. It is off by default, so a chain of services keeps
	// the id the first one assigned.
	force bool
}

// max_id_len is the longest inbound id the middleware accepts. An id is a
// correlation key, not a payload: a longer value is refused and replaced,
// because it would otherwise be copied into every log line that names the
// request.
const max_id_len = 128

// new returns a middleware that gives every request an id and advertises it in
// the response header, so a client can quote the id of the request that failed.
//
// An id the request already carries is reused as it is, unless `force` is set:
// that is how an id assigned by a proxy or an upstream service reaches the
// logs of every hop. A value that is not 1 to 128 printable ASCII bytes is
// replaced instead, so a client cannot put a space, a control byte or a
// kilobyte of text into the response header and the log line.
//
// A generated id is a time-ordered UUIDv7 from a generator that is created once,
// when the middleware is: it sorts by time, needs no lock and reads no entropy
// per request.
//
// The middleware writes the header before it calls `next` and commits it, so a
// handler and every inner middleware read it through `c.resp.header_custom`, and
// the header survives the error renderer, which drops the headers a failed
// handler wrote but not a committed one. Installed with `App.use`, it covers every
// request, a 404 included; installed on a group, only the group's matched routes.
//
//	app := vix.new(&State{})
//	app.use(request_id.new())
pub fn new(opts RequestIdOpts) vix.Middleware {
	check_header_name(opts.header)
	header := opts.header
	force := opts.force
	gen := uuidv7.new() or {
		panic('vix.middleware.request_id: no system entropy for the id generator: ${err.msg()}')
	}
	return fn [header, force, gen] (next vix.Handler) vix.Handler {
		return fn [header, force, gen, next] (mut c vix.Ctx) ! {
			mut id := ''
			if !force {
				id = inbound_id(c.req.raw_header(header))
			}
			if id == '' {
				id = gen.next()
			}
			c.resp.keep_header_custom(header, id)!
			next(mut c)!
		}
	}
}

// check_header_name rejects a name the middleware cannot use at startup, so a
// misconfiguration is not a response that silently carries no id. The probe
// writes into a throwaway response, so the check costs nothing per request.
fn check_header_name(name string) {
	if !valid_header_name(name) {
		panic('vix.middleware.request_id: RequestIdOpts.header "${name}" is not an HTTP header name')
	}
	mut probe := vix.Response{}
	probe.keep_header_custom(name, 'probe') or {
		panic('vix.middleware.request_id: RequestIdOpts.header "${name}" is not a usable response header: ${err.msg()}')
	}
	if probe.content_type_is_set() {
		panic('vix.middleware.request_id: RequestIdOpts.header "${name}" is the response Content-Type')
	}
	if probe.header_custom(name) == '' {
		panic('vix.middleware.request_id: RequestIdOpts.header "${name}" is a header the transport owns')
	}
}

// inbound_id returns the id the request carries when it is acceptable, and `''`
// when the middleware has to generate one. The value is a temporary view of the
// request header; the caller passes it to `keep_header_custom`, which validates
// and copies it into the response header block, so no copy is made here and the
// view never outlives the call.
fn inbound_id(raw []u8) string {
	// Two bytes of slack for the spaces or tabs a parser may leave around a value.
	if raw.len == 0 || raw.len > max_id_len + 2 {
		return ''
	}
	mut start := 0
	mut end := raw.len
	for start < end && is_trim_space(raw[start]) {
		start++
	}
	for end > start && is_trim_space(raw[end - 1]) {
		end--
	}
	if start >= end {
		return ''
	}
	id := unsafe { reuse_data_as_string(raw[start..end]) }
	if !valid_id(id) {
		return ''
	}
	return id
}

// is_trim_space matches the bytes V's `trim_space` strips from a string.
@[inline]
fn is_trim_space(c u8) bool {
	return c == ` ` || (c >= `\t` && c <= `\r`)
}

// valid_id accepts 1 to 128 printable ASCII bytes. A space would make the
// `id=...` field of a text log line ambiguous, a control byte would let a
// request break the line, and a longer value is amplification.
fn valid_id(id string) bool {
	if id == '' || id.len > max_id_len {
		return false
	}
	for ch in id {
		if ch < 0x21 || ch > 0x7E {
			return false
		}
	}
	return true
}

// valid_header_name accepts the token characters of RFC 9110, so a misconfigured
// name cannot corrupt the response header block.
fn valid_header_name(name string) bool {
	if name == '' {
		return false
	}
	for ch in name {
		if !is_token_char(ch) {
			return false
		}
	}
	return true
}

// is_token_char reports whether `ch` may appear in an HTTP field name.
@[inline]
fn is_token_char(ch u8) bool {
	return (ch >= `0` && ch <= `9`) || (ch >= `A` && ch <= `Z`)
		|| (ch >= `a` && ch <= `z`) || ch == 33 || ch == 35 || ch == 36 || ch == 37
		|| ch == 38 || ch == 39 || ch == 42 || ch == 43 || ch == 45 || ch == 46
		|| ch == 94 || ch == 95 || ch == 96 || ch == 124 || ch == 126
}
