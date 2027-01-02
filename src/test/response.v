module test

import io
import json2
import vix

// TestResponse is the answer a `Client` got back: the status and the body of the
// `vix.Reply` the chain produced, plus a copy of the response header block the
// handler wrote through the context, with the assertions a test needs.
pub struct TestResponse {
	response vix.Reply
	headers  []u8
	conn     vix.Conn
}

// conn returns the connection the test attached with `Client.attach_conn`, the
// same value the handler saw, or `none` for a request sent without one. It is how
// a handler that took the connection over is inspected: compare `writes`, `closed`
// and the bytes read from `reads`.
pub fn (r &TestResponse) conn() ?vix.Conn {
	if r.conn == vix.Conn(unsafe { nil }) {
		return none
	}
	return r.conn
}

// status returns the response status code.
pub fn (r &TestResponse) status() int {
	return r.response.status
}

// text returns the text body, or `''` for a file or a stream, which have no
// in-memory body to compare.
pub fn (r &TestResponse) text() string {
	match r.response.body {
		vix.Text { return r.response.body.value }
		else { return '' }
	}
}

// body returns the bytes of the text body, or an empty slice for a file or a
// stream.
pub fn (r &TestResponse) body() []u8 {
	match r.response.body {
		vix.Text { return r.response.body.value.bytes() }
		else { return []u8{} }
	}
}

// raw returns the response the chain produced, for a test that needs the body
// variant itself: a file or a stream has no in-memory text to compare.
pub fn (r &TestResponse) raw() vix.Reply {
	return r.response
}

// header returns the first value of `name`, compared case-insensitively, or `''`
// when the header is absent.
pub fn (r &TestResponse) header(name vix.HeaderName) string {
	return r.header_custom(name.str())
}

// header_custom is `header` for a name `HeaderName` does not spell.
pub fn (r &TestResponse) header_custom(name string) string {
	value := vix.header_value(r.headers, name)
	if value != '' {
		return value
	}
	// A handler's content type is a default, not a header, so a response that did
	// not set one still reports what the adapter writes.
	if name.to_lower() == 'content-type' {
		return r.response.content_type
	}
	return ''
}

// header_values returns every value of `name` in order, which is what a repeated
// header such as `Set-Cookie` needs.
pub fn (r &TestResponse) header_values(name vix.HeaderName) []string {
	return r.header_values_custom(name.str())
}

// header_values_custom is `header_values` for a name `HeaderName` does not spell.
pub fn (r &TestResponse) header_values_custom(name string) []string {
	return vix.header_values(r.headers, name)
}

// has_header reports whether the response carries `name`, in any case.
pub fn (r &TestResponse) has_header(name vix.HeaderName) bool {
	return r.header(name) != ''
}

// has_header_custom is `has_header` for a name `HeaderName` does not spell.
pub fn (r &TestResponse) has_header_custom(name string) bool {
	return r.header_custom(name) != ''
}

// stream runs the producer of a `Stream` body against a recorder and returns
// every chunk joined, so a streaming handler is checked without a socket. It
// returns `''` for a body that is not a stream, and an error when the producer
// fails.
pub fn (r &TestResponse) stream() !string {
	produce := match r.response.body {
		vix.Stream { r.response.body.produce }
		else { return '' }
	}
	if isnil(produce) {
		return ''
	}
	mut recorder := StreamRecorder{}
	mut writer := io.Writer(&recorder)
	produce(mut writer)!
	return recorder.chunks.join('')
}

// StreamRecorder is the `io.Writer` of `TestResponse.stream`: it keeps the chunks
// in memory instead of sending them.
struct StreamRecorder {
mut:
	chunks []string
}

fn (mut r StreamRecorder) write(chunk []u8) !int {
	r.chunks << chunk.bytestr()
	return chunk.len
}

// json decodes the text body into `T`. A body that is not valid JSON, or does not
// fit `T`, is an error.
pub fn (r &TestResponse) json[T]() !T {
	return json2.decode[T](r.text())
}
