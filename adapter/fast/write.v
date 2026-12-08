module fast

import strings
import vix

// write_response serializes a response into the connection's output buffer. A
// `Text` body is written in full; `File` and `Stream` answer 501 until their
// writer lands. The request method is needed for HEAD and the status for 204/304,
// both of which carry no body.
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
	// body or a Content-Length.
	bodyless := status == 204 || status == 304
	out << 'HTTP/1.1 ${status} ${reason(status)}\r\n'.bytes()
	for header in response.headers {
		if !valid_header(header.key, header.value) {
			eprintln('${err_prefix}skipping a response header with a line break')
			continue
		}
		if strings.equal_fold(header.key, 'content-length') {
			continue
		}
		out << '${header.key}: ${header.value}\r\n'.bytes()
	}
	if !bodyless {
		out << 'Content-Length: ${body.len}\r\n'.bytes()
	}
	out << '\r\n'.bytes()
	// A HEAD response carries the header fields of the GET response, including its
	// Content-Length, but no body.
	if !bodyless && !is_head(method) {
		out << body.bytes()
	}
}

// is_head reports whether the request method is HEAD without allocating a string
// for every response.
@[inline]
fn is_head(method []u8) bool {
	return method.len == 4 && method[0] == `H` && method[1] == `E` && method[2] == `A`
		&& method[3] == `D`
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
