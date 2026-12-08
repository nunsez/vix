module fast

import strings
import vix

// write_response serializes a response into the connection's output buffer. A
// `Text` body is written in full; `File` and `Stream` answer 501 until their
// writer lands. The request method is needed for HEAD and the status for 204/304,
// both of which carry no body.
//
// The whole response is sized first and written in one pass: a single capacity
// check, then one copy per part. No intermediate string is built, so a response
// allocates only when the connection's buffer has to grow.
fn write_response(mut out []u8, response vix.Response, method []u8) {
	mut status := response.status
	mut body := ''
	match response.body {
		vix.Text {
			body = response.body.value
		}
		vix.File {
			status = 501
			body = 'file responses are not implemented by the fasthttp adapter yet'
		}
		vix.Stream {
			status = 501
			body = 'stream responses are not implemented by the fasthttp adapter yet'
		}
	}
	// A 204 and a 304 are terminated by the header section and must not carry a
	// body or a Content-Length. The check is on the final status, so a `File` or a
	// `Stream` answered with 501 still carries its explanation.
	bodyless := status == 204 || status == 304
	phrase := reason(status)
	mut size := 9 + decimal_len(status) + 1 + phrase.len + 2 // "HTTP/1.1 " status " " phrase CRLF
	for header in response.headers {
		if !valid_header(header.key, header.value) {
			eprintln('${err_prefix}skipping a response header with a line break')
			continue
		}
		if transport_header(header.key) {
			continue
		}
		size += header.key.len + 2 + header.value.len + 2 // name ": " value CRLF
	}
	if !bodyless {
		size += 16 + decimal_len(body.len) + 2 // "Content-Length: " length CRLF
	}
	size += 2 // the empty line before the body
	with_body := !bodyless && !is_head(method)
	if with_body {
		size += body.len
	}

	out.ensure_cap(out.len + size)
	unsafe {
		mut at := out.len
		at = put_bytes(out, at, 'HTTP/1.1 ')
		at = put_decimal(out, at, status)
		at = put_bytes(out, at, ' ')
		at = put_bytes(out, at, phrase)
		at = put_bytes(out, at, '\r\n')
		for header in response.headers {
			if !valid_header(header.key, header.value) || transport_header(header.key) {
				continue
			}
			at = put_bytes(out, at, header.key)
			at = put_bytes(out, at, ': ')
			at = put_bytes(out, at, header.value)
			at = put_bytes(out, at, '\r\n')
		}
		if !bodyless {
			at = put_bytes(out, at, 'Content-Length: ')
			at = put_decimal(out, at, body.len)
			at = put_bytes(out, at, '\r\n')
		}
		at = put_bytes(out, at, '\r\n')
		if with_body {
			at = put_bytes(out, at, body)
		}
		out.len = at
	}
}

// put_bytes copies `s` into `out` at `at` and returns the offset after it. The
// caller has already reserved the space, so this is a plain copy with no growth
// check and no temporary array.
@[direct_array_access; inline; unsafe]
fn put_bytes(out []u8, at int, s string) int {
	if s != '' {
		unsafe { vmemcpy(&u8(out.data) + at, s.str, s.len) }
	}
	return at + s.len
}

// put_decimal writes `n` in decimal at `at` and returns the offset after it. The
// caller has already reserved the space, so the write is unchecked. The magnitude
// is unsigned so `min_i32` and `min_i64` format correctly.
@[direct_array_access; inline; unsafe]
fn put_decimal(out []u8, at int, n int) int {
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
fn decimal_len(n int) int {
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

// is_head reports whether the request method is HEAD without allocating a string
// for every response.
@[inline]
fn is_head(method []u8) bool {
	return method.len == 4 && method[0] == `H` && method[1] == `E` && method[2] == `A`
		&& method[3] == `D`
}

// transport_header reports whether the adapter owns the header, so a value a
// handler set cannot contradict what the transport writes: `Content-Length` is
// always the real length, `Transfer-Encoding` would ask for a framing the writer
// does not produce (and next to a `Content-Length` it is a smuggling pair), and
// the connection lifetime is `ResponseControl.should_close`, not a header.
fn transport_header(key string) bool {
	return strings.equal_fold(key, 'content-length')
		|| strings.equal_fold(key, 'transfer-encoding') || strings.equal_fold(key, 'connection')
}

// valid_header rejects a name or a value that contains a line break. A `\r\n` in
// either one is response splitting, and the serializer is the last place that can
// see every header, including the ones middleware added.
fn valid_header(key string, value string) bool {
	return !key.contains('\r') && !key.contains('\n') && !value.contains('\r')
		&& !value.contains('\n')
}

// reason returns the reason phrase of a status code. An unknown code gets a
// generic phrase, which is valid: the phrase is advisory and clients read the
// number.
fn reason(status int) string {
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
