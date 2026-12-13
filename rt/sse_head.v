module rt

import strings
import vix

// sse_head_owned returns the header the head writes itself that `name` spells,
// or `none` when a caller may supply it. The framing and the type of a stream are
// the reason the head is built here and not by a handler, so a caller cannot
// change them.
fn sse_head_owned(name string) ?vix.HeaderName {
	if strings.equal_fold(name, vix.HeaderName.content_type.str()) {
		return vix.HeaderName.content_type
	}
	if strings.equal_fold(name, vix.HeaderName.connection.str()) {
		return vix.HeaderName.connection
	}
	if strings.equal_fold(name, vix.HeaderName.content_length.str()) {
		return vix.HeaderName.content_length
	}
	if strings.equal_fold(name, vix.HeaderName.transfer_encoding.str()) {
		return vix.HeaderName.transfer_encoding
	}
	return none
}

// sse_head returns the head of an event-stream response: the status line, the
// headers every event stream carries and the blank line that ends the head, ready
// to be written on a connection a handler took over. A handler must not assemble
// this head itself: an event stream has no length to announce, so it is
// `Connection: close` and carries neither `Content-Length` nor chunked framing,
// and a wrong header turns the stream into a response the client buffers.
//
// `headers` are appended after the four fixed ones, in order, for a header a
// stream may add (a CORS grant); a duplicate of `Cache-Control` is allowed,
// because the stream may need `no-transform` next to the fixed `no-cache`. A name
// or a value with `\r` or `\n` is an error, because it would end the field early
// and inject a second one, and so is an empty name, one of the headers the head
// owns (`Content-Type`, `Connection`, `Content-Length`, `Transfer-Encoding`,
// `X-Accel-Buffering`) and a status below 200, because a `1xx` is not a final
// response.
//
// `SSEEvent.encode_into` writes the body:
//
//	mut conn := c.detach()!
//	conn.write(rt.sse_head(200, [])!)!
//	mut buf := strings.new_builder(128)
//	for i in 1 .. 4 {
//		buf.clear()
//		vix.SSEEvent{data: 'tick ${i}'}.encode_into(mut buf)!
//		conn.write(buf)!
//	}
pub fn sse_head(status int, headers []vix.HeaderKV) ![]u8 {
	if status < 200 || status > 599 {
		return error('rt: sse_head status must be 200..599, got ${status}')
	}
	mut out := []u8{cap: 128}
	out << 'HTTP/1.1 '.bytes()
	out << status.str().bytes()
	out << ' '.bytes()
	out << status_phrase(status).bytes()
	out << '\r\n'.bytes()
	sse_head_line(mut out, vix.HeaderName.content_type.str(), 'text/event-stream')!
	sse_head_line(mut out, vix.HeaderName.cache_control.str(), 'no-cache')!
	sse_head_line(mut out, vix.HeaderName.connection.str(), 'close')!
	// nginx buffers a response it considers small, which turns a live stream into
	// one burst at the end. Every other proxy ignores the header.
	sse_head_line(mut out, 'X-Accel-Buffering', 'no')!
	for header in headers {
		if owned := sse_head_owned(header.key) {
			return error("rt: sse_head writes '${owned.str()}' itself")
		}
		if strings.equal_fold(header.key, 'x-accel-buffering') {
			return error("rt: sse_head writes 'X-Accel-Buffering' itself")
		}
		sse_head_line(mut out, header.key, header.value)!
	}
	out << '\r\n'.bytes()
	return out
}

// sse_head_line appends one `Name: value` line after checking it: a name or a
// value with a line break would split the head, and an empty name cannot be
// written.
fn sse_head_line(mut out []u8, name string, value string) ! {
	if name == '' {
		return error('rt: sse_head header name must not be empty')
	}
	if has_line_break(name) {
		return error('rt: sse_head header name carries a line break')
	}
	if has_line_break(value) {
		return error("rt: sse_head header '${name}' carries a line break")
	}
	out << name.bytes()
	out << ': '.bytes()
	out << value.bytes()
	out << '\r\n'.bytes()
}

// has_line_break reports whether a header name or value would end its line
// early. `\r` and `\n` are the two bytes a head is split on.
fn has_line_break(s string) bool {
	for i in 0 .. s.len {
		if s[i] == `\r` || s[i] == `\n` {
			return true
		}
	}
	return false
}

// status_phrase returns the reason phrase of a status code. The phrase is
// advisory — a client reads the number — so an unknown code gets a generic one
// instead of an error.
fn status_phrase(status int) string {
	return match status {
		200 { 'OK' }
		201 { 'Created' }
		202 { 'Accepted' }
		204 { 'No Content' }
		206 { 'Partial Content' }
		301 { 'Moved Permanently' }
		302 { 'Found' }
		304 { 'Not Modified' }
		307 { 'Temporary Redirect' }
		308 { 'Permanent Redirect' }
		400 { 'Bad Request' }
		401 { 'Unauthorized' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		405 { 'Method Not Allowed' }
		409 { 'Conflict' }
		413 { 'Payload Too Large' }
		415 { 'Unsupported Media Type' }
		416 { 'Range Not Satisfiable' }
		422 { 'Unprocessable Content' }
		429 { 'Too Many Requests' }
		431 { 'Request Header Fields Too Large' }
		500 { 'Internal Server Error' }
		501 { 'Not Implemented' }
		502 { 'Bad Gateway' }
		503 { 'Service Unavailable' }
		504 { 'Gateway Timeout' }
		else { 'Unknown' }
	}
}
