module test

import json2
import vix

// TestResponse is the answer a `Client` got back: the status, the body and the
// headers of the `vix.Response` the chain produced, with the assertions a test
// needs.
pub struct TestResponse {
	response vix.Response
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
pub fn (r &TestResponse) raw() vix.Response {
	return r.response
}

// header returns the first value of `name`, compared case-insensitively, or `''`
// when the header is absent.
pub fn (r &TestResponse) header(name string) string {
	lowered := name.to_lower()
	for h in r.response.headers {
		if h.key.to_lower() == lowered {
			return h.value
		}
	}
	return ''
}

// has_header reports whether the response carries `name`, in any case.
pub fn (r &TestResponse) has_header(name string) bool {
	return r.header(name) != ''
}

// json decodes the text body into `T`. A body that is not valid JSON, or does not
// fit `T`, is an error.
pub fn (r &TestResponse) json[T]() !T {
	return json2.decode[T](r.text())
}
