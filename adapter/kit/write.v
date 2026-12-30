module kit

import vix
import vix.internal.http as ihttp

const chunked_header = '${vix.HeaderName.transfer_encoding.str()}: chunked\r\n'
const close_header = '${vix.HeaderName.connection.str()}: close\r\n'
const content_length_prefix = '${vix.HeaderName.content_length.str()}: '
const content_type_prefix = '${vix.HeaderName.content_type.str()}: '

// Head is the part of a response that is serialized before any body: the status,
// the header block the serializer keeps and the framing. `chunked` replaces
// `Content-Length` with `Transfer-Encoding: chunked`, which is what a stream
// needs; a bodyless status carries neither, and `close` tells the client the
// connection ends after the body. `date` is the complete `Date: ...\r\n` line
// the transport owns; an empty value omits the header.
pub struct Head {
pub mut:
	status       int
	headers      []u8
	content_type string
	extra        string
	date         string
	length       i64
	chunked      bool
	close        bool
}

// write_response serializes a response whose body is in memory. The whole
// response is sized first and written in one pass: a single capacity check, then
// one copy per part. No intermediate string is built, so a response allocates
// only when the connection's buffer has to grow.
//
// A `File` and a `Stream` have their own writers, because neither body is in
// memory; a `Reply` whose body is one of them reaches this function only as a
// replacement it built itself. The response carries no `Date` line; an adapter
// that owns the transport clock calls `write_response_dated`.
pub fn write_response(mut out []u8, c &vix.Ctx, method []u8) {
	write_response_dated(mut out, c, method, '')
}

// ResponseBody is the body part of a split response: the bytes a transport can
// send with the head in one scatter-gather call, and whether the response framing
// includes them. The pointer is borrowed for the request.
pub struct ResponseBody {
pub:
	ptr       voidptr
	len       int
	with_body bool
}

// response_body_info extracts the in-memory body and whether the response carries
// it. `is_bytes` picks the default content type for a byte body.
fn response_body_info(c &vix.Ctx, method []u8) (voidptr, int, bool, bool) {
	mut body_ptr := voidptr(unsafe { nil })
	mut body_len := 0
	mut is_bytes := false
	match c.resp.body {
		vix.Text {
			body_ptr = voidptr(c.resp.body.value.str)
			body_len = c.resp.body.value.len
		}
		vix.Bytes {
			body_ptr = voidptr(c.resp.body_buf.data)
			body_len = c.resp.body_buf.len
			is_bytes = true
		}
		vix.BytesView {
			view := c.resp.view_bytes()
			body_ptr = voidptr(view.data)
			body_len = view.len
			is_bytes = true
		}
		else {}
	}
	// A 1xx, 204, 205 and 304 are terminated by the header section and must not
	// carry a body. The check is on the final status, so a replacement response
	// keeps its own framing.
	with_body := !bodyless(c.resp.status) && !is_head(method)
	return body_ptr, body_len, is_bytes, with_body
}

// response_head builds the head shared by the whole and split writers, so the
// framing and default content type have one definition.
fn response_head(c &vix.Ctx, date string, body_len int, is_bytes bool) Head {
	content_type := if is_bytes && !c.resp.content_type_is_set() && c.resp.content_type == '' {
		'application/octet-stream'
	} else {
		c.resp.content_type_or(c.resp.content_type)
	}
	return Head{
		status:       c.resp.status
		headers:      c.resp.headers
		content_type: content_type
		date:         date
		length:       i64(body_len)
	}
}

// write_response_head_dated serializes only the head of an in-memory response,
// with the complete `Date: ...\r\n` line the transport passed in `date`, and
// returns the body bytes so the transport can send both with scatter-gather.
pub fn write_response_head_dated(mut out []u8, c &vix.Ctx, method []u8, date string) ResponseBody {
	body_ptr, body_len, is_bytes, with_body := response_body_info(c, method)
	head := response_head(c, date, body_len, is_bytes)
	write_head(mut out, head)
	return ResponseBody{
		ptr:       body_ptr
		len:       body_len
		with_body: with_body
	}
}

// write_response_dated serializes an in-memory response and writes the complete
// `Date: ...\r\n` line the transport passed in `date` before the framing.
pub fn write_response_dated(mut out []u8, c &vix.Ctx, method []u8, date string) {
	body_ptr, body_len, is_bytes, with_body := response_body_info(c, method)
	head := response_head(c, date, body_len, is_bytes)
	// One pass: the header block is already a byte slice, so the only unknown is
	// the fixed part of the head — the status line, the framing and the closing
	// line — which is bounded by 128 bytes. Reserving it up front removes the
	// sizing pass without an unchecked write.
	out.ensure_cap(out.len + head.headers.len + head.content_type.len + head.extra.len + head.date.len +
		128 + if with_body { body_len } else { 0 })
	mut at := unsafe { put_head(out, out.len, head) }
	if with_body {
		at = unsafe { put_raw(out, at, body_ptr, body_len) }
	}
	unsafe {
		out.len = at
	}
}

// write_head serializes a head without a body into `out`.
pub fn write_head(mut out []u8, head Head) {
	out.ensure_cap(out.len + head_size(head))
	at := unsafe { put_head(out, out.len, head) }
	unsafe {
		out.len = at
	}
}

// head_size returns the number of bytes `put_head` writes for `head`. A caller
// reserves that many and then writes without a bounds check, so the two must
// agree for every shape of head.
pub fn head_size(head Head) int {
	line := status_line(head.status)
	// "HTTP/1.1 " status " " phrase CRLF, unless the table already has the whole line
	mut size := if line != '' {
		line.len
	} else {
		9 + decimal_len(i64(head.status)) + 1 + reason(head.status).len + 2
	}
	size += head.headers.len
	if head.content_type != '' {
		size += content_type_prefix.len + head.content_type.len + 2
	}
	size += head.extra.len
	size += head.date.len
	if !bodyless(head.status) {
		if head.chunked {
			size += chunked_header.len
		} else {
			size += content_length_prefix.len + decimal_len(head.length) + 2
		}
	}
	if head.close {
		size += close_header.len
	}
	return size + 2 // the empty line before the body
}

// put_head writes the status line, the headers the serializer keeps, the framing and
// the empty line into `out` at `at`, and returns the offset after them. The
// caller has reserved the space `head_size` reported.
pub fn put_head(out []u8, at int, head Head) int {
	mut pos := at
	unsafe {
		line := status_line(head.status)
		if line != '' {
			pos = put_bytes(out, pos, line)
		} else {
			pos = put_bytes(out, pos, 'HTTP/1.1 ')
			pos = put_decimal(out, pos, i64(head.status))
			pos = put_bytes(out, pos, ' ')
			pos = put_bytes(out, pos, reason(head.status))
			pos = put_bytes(out, pos, '\r\n')
		}
		pos = put_raw(out, pos, voidptr(head.headers.data), head.headers.len)
		if head.content_type != '' {
			pos = put_bytes(out, pos, content_type_prefix)
			pos = put_bytes(out, pos, head.content_type)
			pos = put_bytes(out, pos, '\r\n')
		}
		pos = put_bytes(out, pos, head.extra)
		pos = put_bytes(out, pos, head.date)
		if !bodyless(head.status) {
			if head.chunked {
				pos = put_bytes(out, pos, chunked_header)
			} else {
				pos = put_bytes(out, pos, content_length_prefix)
				pos = put_decimal(out, pos, head.length)
				pos = put_bytes(out, pos, '\r\n')
			}
		}
		if head.close {
			pos = put_bytes(out, pos, close_header)
		}
		pos = put_bytes(out, pos, '\r\n')
	}
	return pos
}

// put_raw copies `len` bytes from `src` into `out` at `at` and returns the offset
// after them. The caller has already reserved the space, so this is a plain copy
// with no growth check and no temporary array.
@[direct_array_access; inline; unsafe]
pub fn put_raw(out []u8, at int, src voidptr, len int) int {
	if len > 0 {
		unsafe { vmemcpy(&u8(out.data) + at, src, len) }
	}
	return at + len
}

// put_bytes copies `s` into `out` at `at` and returns the offset after it. The
// caller has already reserved the space, so this is a plain copy with no growth
// check and no temporary array.
@[direct_array_access; inline; unsafe]
pub fn put_bytes(out []u8, at int, s string) int {
	return unsafe { put_raw(out, at, voidptr(s.str), s.len) }
}

// put_decimal writes `n` in decimal at `at` and returns the offset after it. The
// caller has already reserved the space, so the write is unchecked. The magnitude
// is unsigned so `min_i64` formats correctly.
@[direct_array_access; inline; unsafe]
pub fn put_decimal(out []u8, at int, n i64) int {
	mut magnitude := u64(n)
	mut pos := at
	if n < 0 {
		out[pos] = `-`
		pos++
		magnitude = u64(0) - magnitude
	}
	if magnitude == 0 {
		out[pos] = `0`
		return pos + 1
	}
	mut digits := [20]u8{} // max_u64 is 20 digits
	mut i := digits.len
	mut x := magnitude
	for x != 0 {
		i--
		digits[i] = u8(x % 10) + u8(`0`)
		x /= 10
	}
	count := digits.len - i
	unsafe { vmemcpy(&u8(out.data) + pos, &digits[i], count) }
	return pos + count
}

// decimal_len returns the number of bytes `put_decimal` writes for `n`.
@[inline]
pub fn decimal_len(n i64) int {
	mut magnitude := u64(n)
	mut sign := 0
	if n < 0 {
		sign = 1
		magnitude = u64(0) - magnitude
	}
	mut count := 1
	mut x := magnitude
	for x >= 10 {
		x /= 10
		count++
	}
	return sign + count
}

// bodyless reports whether the status is terminated by the header section: a 1xx,
// 204, 205 and 304 carry neither a body nor a framing header.
@[inline]
pub fn bodyless(status int) bool {
	return (status >= 100 && status < 200) || status == 204 || status == 205
		|| status == 304
}

// is_head reports whether the request method is HEAD without allocating a string
// for every response. Like the router's method mapping it ignores ASCII case, so a
// lowercase `head` still gets HEAD semantics.
@[inline]
pub fn is_head(method []u8) bool {
	return method.len == 4 && (method[0] | 32) == `h` && (method[1] | 32) == `e`
		&& (method[2] | 32) == `a` && (method[3] | 32) == `d`
}

// resolve_content_type picks the `Content-Type` the serializer writes: the value
// the response carries, then the one a handler set in the block, then the
// caller's default. The block is scanned only when the response carries none,
// which is the file and stream path, not the hot in-memory one.
pub fn resolve_content_type(headers []u8, preferred string, fallback string) string {
	if preferred != '' {
		return preferred
	}
	if has_header(headers, vix.HeaderName.content_type.str()) {
		return ''
	}
	return fallback
}

// has_header reports whether the raw block carries `name`, compared
// case-insensitively.
pub fn has_header(headers []u8, name string) bool {
	return ihttp.has_header(headers, name)
}

// status_line returns the whole status line of a code the serializer knows as one
// constant string, so a common response copies seventeen bytes once instead of
// assembling the line from five pieces and looking the reason up. A code outside
// the table is assembled by `put_head`, because its reason is `Unknown`.
pub fn status_line(status int) string {
	return match status {
		100 { 'HTTP/1.1 100 Continue\r\n' }
		200 { 'HTTP/1.1 200 OK\r\n' }
		201 { 'HTTP/1.1 201 Created\r\n' }
		202 { 'HTTP/1.1 202 Accepted\r\n' }
		204 { 'HTTP/1.1 204 No Content\r\n' }
		206 { 'HTTP/1.1 206 Partial Content\r\n' }
		301 { 'HTTP/1.1 301 Moved Permanently\r\n' }
		302 { 'HTTP/1.1 302 Found\r\n' }
		304 { 'HTTP/1.1 304 Not Modified\r\n' }
		307 { 'HTTP/1.1 307 Temporary Redirect\r\n' }
		308 { 'HTTP/1.1 308 Permanent Redirect\r\n' }
		400 { 'HTTP/1.1 400 Bad Request\r\n' }
		401 { 'HTTP/1.1 401 Unauthorized\r\n' }
		403 { 'HTTP/1.1 403 Forbidden\r\n' }
		404 { 'HTTP/1.1 404 Not Found\r\n' }
		405 { 'HTTP/1.1 405 Method Not Allowed\r\n' }
		409 { 'HTTP/1.1 409 Conflict\r\n' }
		413 { 'HTTP/1.1 413 Payload Too Large\r\n' }
		415 { 'HTTP/1.1 415 Unsupported Media Type\r\n' }
		416 { 'HTTP/1.1 416 Range Not Satisfiable\r\n' }
		422 { 'HTTP/1.1 422 Unprocessable Content\r\n' }
		429 { 'HTTP/1.1 429 Too Many Requests\r\n' }
		431 { 'HTTP/1.1 431 Request Header Fields Too Large\r\n' }
		500 { 'HTTP/1.1 500 Internal Server Error\r\n' }
		501 { 'HTTP/1.1 501 Not Implemented\r\n' }
		502 { 'HTTP/1.1 502 Bad Gateway\r\n' }
		503 { 'HTTP/1.1 503 Service Unavailable\r\n' }
		504 { 'HTTP/1.1 504 Gateway Timeout\r\n' }
		else { '' }
	}
}

// reason returns the reason phrase of a status code. An unknown code gets a
// generic phrase, which is valid: the phrase is advisory and clients read the
// number.
pub fn reason(status int) string {
	return match status {
		100 { 'Continue' }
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
