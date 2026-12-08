module vix

import os

// The expiry guard panics, so it is proven in a subprocess: the test binary
// re-runs itself with a probe argument and only the probe reaches the call.
const expired_probe_body = '--vtest-raw-body-after-request'
const expired_probe_header = '--vtest-raw-header-after-request'

// ctx_app_state is the user struct of the reset test: `vix.new` needs one, and the
// test only checks that the app pointer survives a reset.
@[heap]
struct CtxAppState {}

struct CtxFixture {
	path    string
	query   string
	headers string
	body    string
}

fn fixture(f CtxFixture) Ctx {
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    f.path.bytes()
		query:   f.query.bytes()
		headers: f.headers.bytes()
		body:    f.body.bytes()
	}
	return Ctx{
		raw: raw
	}
}

fn testsuite_begin() {
	if os.args.len == 2 {
		match os.args[1] {
			expired_probe_body {
				mut c := fixture(path: '/x', body: 'hello')
				c.expired = true
				println(c.raw_body().len)
				exit(0)
			}
			expired_probe_header {
				mut c := fixture(path: '/x', headers: 'X-Token: t\r\n')
				c.expired = true
				println(c.raw_header('x-token').len)
				exit(0)
			}
			else {}
		}
	}
}

fn test_ctx_size() {
	// The response lives in the context, so the budget covers the request, the
	// header block and the status/body/content-type triple. A new field has to be
	// paid for here.
	assert sizeof(Ctx) <= 384
}

fn test_raw_request_size() {
	// five borrowed slices and the header count the adapter supplies
	assert sizeof(RawRequest) == 5 * sizeof([]u8) + sizeof(i64)
}

fn test_param_table() {
	mut c := fixture(path: '/x')
	c.params = [
		ParamKV{
			key:   'slug'
			value: 'a%2Fb'
		},
		ParamKV{
			key:   'name'
			value: 'hello%20world'
		},
		ParamKV{
			key:   'raw'
			value: 'a+b'
		}
		ParamKV{
			key:   'tail'
			value: 'x%41'
		},
	]
	assert c.param('slug') == 'a/b'
	assert c.param('name') == 'hello world'
	assert c.param('raw') == 'a+b', '`+` is not a space in a path segment'
	assert c.param('tail') == 'xA', 'an escape at the end of the value must be decoded'
	assert c.param('missing') == ''
}

fn test_param_returns_a_copy() {
	mut c := fixture(path: '/x')
	c.params = [
		ParamKV{
			key:   'id'
			value: '42'
		},
	]
	got := c.param('id')
	assert got == '42'
	unsafe {
		assert got.str != c.params[0].value.str, 'param() must copy, not alias the stored value'
	}
}

fn test_param_int_strict() {
	mut c := fixture(path: '/x')
	c.params = [
		ParamKV{
			key:   'id'
			value: '42'
		},
		ParamKV{
			key:   'bad'
			value: '12abc'
		},
		ParamKV{
			key:   'big'
			value: '9223372036854775807'
		},
		ParamKV{
			key:   'huge'
			value: '99999999999999999999999'
		},
	]
	assert c.param_int('id')! == 42
	assert c.param_i64('big')! == i64(9223372036854775807)
	mut failed := false
	c.param_int('bad') or { failed = true }
	assert failed, "'12abc' must be an error, not 12"
	failed = false
	c.param_int('missing') or { failed = true }
	assert failed, 'a missing parameter must be an error'
	failed = false
	c.param_int('huge') or { failed = true }
	assert failed, 'an overflowing value must be an error'
}

fn test_query_table() {
	mut c := fixture(
		path:  '/x'
		query: 'a=1&b=two%20words&c=&d=%2Fpath&e=a+b&na%6De=encoded&dup=first&dup=second&tail=x%41'
	)
	assert c.query('a') == '1'
	assert c.query('b') == 'two words'
	assert c.query('c') == ''
	assert c.query('d') == '/path'
	assert c.query('e') == 'a b'
	assert c.query('name') == 'encoded', 'a percent-encoded key must match'
	assert c.query('dup') == 'first', 'the first value wins'
	assert c.query('tail') == 'xA', 'an escape at the end of the value must be decoded'
	assert c.query('missing') == ''
	assert c.query('') == '', 'an empty key is never matched'
}

fn test_query_returns_a_copy() {
	mut c := fixture(path: '/x', query: 'a=1')
	got := c.query('a')
	assert got == '1'
	raw := find_query_value(c.raw.query, 'a') or {
		assert false, 'the fixture must contain the value'
		return
	}
	unsafe {
		assert got.str != raw.data, 'query() must copy, not alias the borrowed query'
	}
}

fn test_query_encoded_key_case() {
	mut c := fixture(path: '/x', query: 'na%6De=y&na%6de=z')
	assert c.query('name') == 'y', 'hex digits are case-insensitive'
}

fn test_query_malformed_escape_stays_literal() {
	mut c := fixture(path: '/x', query: 'q=%zz&r=%2')
	assert c.query('q') == '%zz'
	assert c.query('r') == '%2'
}

fn test_query_int_strict() {
	mut c := fixture(path: '/x', query: 'page=2&bad=12abc&empty=')
	assert c.query_int('page')! == 2
	mut failed := false
	c.query_int('bad') or { failed = true }
	assert failed, "'12abc' must be an error, not 12"
	failed = false
	c.query_int('empty') or { failed = true }
	assert failed, 'an empty value must be an error'
	failed = false
	mut msg := ''
	c.query_int('missing') or {
		failed = true
		msg = err.msg()
	}
	assert failed, 'a missing parameter must be an error'
	assert msg == 'vix: missing or empty query parameter "missing"'
}

fn test_query_string() {
	mut c := fixture(path: '/x', query: 'a=1&b=two%20words')
	assert c.query_string() == 'a=1&b=two%20words'
	empty := fixture(path: '/x')
	assert empty.query_string() == ''
}

fn test_header_case_and_duplicates() {
	mut c := fixture(
		path:    '/x'
		headers: 'Content-Type: text/plain\r\nX-Token: first\r\nx-token: second\r\nX-Empty:\r\n'
	)
	assert c.header(.content_type) == 'text/plain'
	assert c.header_custom('CONTENT-TYPE') == 'text/plain'
	assert c.header_custom('x-token') == 'first', 'the first value wins'
	assert c.header_custom('X-Empty') == ''
	assert c.header_custom('missing') == ''
}

fn test_header_enum_matches_custom() {
	mut c := fixture(path: '/x', headers: 'Authorization: Bearer t\r\nUser-Agent: curl\r\n')
	assert c.header(.authorization) == 'Bearer t'
	assert c.header_custom('authorization') == c.header(.authorization)
	assert c.header_custom('AUTHORIZATION') == c.header(.authorization)
	assert c.header(.user_agent) == 'curl'
	assert c.header(.host) == '', 'an absent header is an empty string, not an error'
}

fn test_header_materialized_once() {
	mut c := fixture(path: '/x', headers: 'A: 1\r\nB: 2\r\n')
	assert c.headers.len == 0
	assert c.header_custom('a') == '1'
	assert c.headers.len == 2
	assert c.header_custom('b') == '2'
	assert c.headers.len == 2
}

fn test_cookie() {
	mut c := fixture(path: '/x', headers: 'Cookie: a=1; b=two%20words; c=3\r\nX-Other: 4\r\n')
	assert c.cookie('a') == '1'
	assert c.cookie('b') == 'two%20words', 'cookie values are not percent-decoded'
	assert c.cookie('c') == '3'
	assert c.cookie('missing') == ''
}

fn test_path_and_body_cached() {
	mut c := fixture(path: '/a/b', body: 'hello')
	assert c.path() == '/a/b'
	assert c.path() == '/a/b'
	assert c.body_str() == 'hello'
	assert c.body_str() == 'hello'
}

fn test_nil_raw_is_safe() {
	mut c := Ctx{}
	assert c.query('a') == ''
	assert c.query_string() == ''
	assert c.param('a') == ''
	assert c.header_custom('a') == ''
	assert c.cookie('a') == ''
	assert c.raw_body().len == 0
	assert c.raw_header('a').len == 0
}

fn test_raw_body_is_borrowed() {
	mut raw := &RawRequest{
		path: '/x'.bytes()
		body: [u8(`h`), `e`, `l`, `l`, `o`]
	}
	mut c := Ctx{
		raw: raw
	}
	body := c.raw_body()
	assert body == 'hello'.bytes()
	assert c.cached_body == '', 'raw_body() must not fill the copy cache'
	raw.body[0] = `j`
	assert body.bytestr() == 'jello', 'raw_body() must point at the adapter buffer, not a copy'
	assert c.body_str() == 'jello', 'body_str() copies the current bytes'
}

fn test_raw_header_is_borrowed() {
	raw := &RawRequest{
		path:    '/x'.bytes()
		headers: 'Content-Type: text/plain\r\nX-Token: first\r\nx-token: second\r\n'.bytes()
	}
	mut c := Ctx{
		raw: raw
	}
	assert c.raw_header('x-token') == 'first'.bytes(), 'the first value wins'
	assert c.raw_header('CONTENT-TYPE') == 'text/plain'.bytes()
	assert c.raw_header('missing').len == 0
	assert c.headers.len == 0, 'raw_header() must not materialize []HeaderKV'
}

fn test_raw_accessors_panic_after_the_request() {
	body_result := os.exec([os.executable(), expired_probe_body])
	assert body_result.exit_code != 0
	assert body_result.output.contains('vix: raw_body() called after the request ended'), body_result.output
	header_result := os.exec([os.executable(), expired_probe_header])
	assert header_result.exit_code != 0
	assert header_result.output.contains('vix: raw_header() called after the request ended'), header_result.output
}

// has_collector reports whether a GC-managed heap exists to measure: with
// `-gc none` there is none, and with `-prealloc` the GC keeps its define but
// nothing goes through the heap, so the allocation measurements below are
// meaningless in both.
fn has_collector() bool {
	$if vgc ? {
		return heap_is_accounted()
	} $else $if gcboehm ? {
		return heap_is_accounted()
	} $else {
		return false
	}
}

// heap_is_accounted asks the heap itself instead of the build mode: a program
// that allocates nothing reports zero, so the caller must skip rather than
// assert on a measurement that did not happen.
fn heap_is_accounted() bool {
	return gc_heap_usage().total_bytes > 0
}

@[noinline]
fn path_only_handler(mut c Ctx, n int) int {
	mut sink := 0
	for _ in 0 .. n {
		sink += c.path().len
	}
	return sink
}

@[noinline]
fn body_handler(path string, body string, n int) int {
	mut sink := 0
	for _ in 0 .. n {
		mut c := fixture(path: path, body: body)
		sink += c.body_str().len
	}
	return sink
}

// test_untouched_body_is_not_copied measures the heap instead of asserting a
// comment: a handler that reads only the path allocates far less than one body
// copy over the whole loop, while the control loop copies the body every time.
fn test_untouched_body_is_not_copied() {
	if !has_collector() {
		return
	}
	body := 'x'.repeat(64 * 1024)
	n := 1000
	mut c := fixture(path: '/a/b', body: body)
	mut before := gc_heap_usage().total_bytes
	mut sink := path_only_handler(mut c, n)
	untouched := gc_heap_usage().total_bytes - before
	before = gc_heap_usage().total_bytes
	sink += body_handler('/a/b', body, n)
	copied := gc_heap_usage().total_bytes - before
	assert sink > 0
	assert untouched < u64(body.len), 'a handler that never touches the body copied it: ${untouched} bytes in ${n} requests'
	assert copied >= u64(n * body.len / 2), 'the control loop must allocate on every request, got ${copied} bytes'
}

fn test_reset_drops_request_data() {
	mut c := fixture(path: '/x', headers: 'X-A: 1\r\n', body: 'hello')
	app := new(&CtxAppState{})
	c.app_ptr = app
	c.params << ParamKV{
		key:   'id'
		value: '7'
	}
	c.state << StateKV{
		key:   'k'
		typ:   'int'
		value: unsafe { nil }
	}
	assert c.header_custom('x-a') == '1'
	assert c.path() == '/x'
	assert c.body_str() == 'hello'
	c.expired = true

	c.reset()

	assert c.params.len == 0
	assert c.state.len == 0
	assert c.headers.len == 0
	assert c.cached_path == ''
	assert c.cached_body == ''
	assert !c.path_ready
	assert !c.body_ready
	assert !c.headers_ready
	assert !c.expired, 'reset() must re-arm the expiry guard'
	assert c.raw_body() == 'hello'.bytes(), 'the adapter-owned raw data is still readable'
	assert c.app_ptr == app, 'app_ptr is per-process and survives a reset'
	assert c.param('id') == ''
	assert c.header_custom('x-a') == '1', 'headers are rebuilt from the raw block, which the adapter owns'
	assert c.headers.len == 1
}

// test_reset_reuses_backing_arrays proves "clear, never reallocate" the way the
// contract can actually be checked: the slices keep their data pointer and
// capacity across 100k resets, so the reuse path allocates nothing.
fn test_reset_reuses_backing_arrays() {
	mut c := fixture(path: '/x', headers: 'X-A: 1\r\n')
	for _ in 0 .. 8 {
		c.params << ParamKV{
			key:   'id'
			value: '1'
		}
		c.headers << HeaderKV{
			key:   'X-A'
			value: '1'
		}
		c.state << StateKV{
			key:   'k'
			typ:   'int'
			value: unsafe { nil }
		}
	}
	params_data, params_cap := c.params.data, c.params.cap
	headers_data, headers_cap := c.headers.data, c.headers.cap
	state_data, state_cap := c.state.data, c.state.cap
	for _ in 0 .. 100_000 {
		c.reset()
		assert c.params.len == 0
		assert c.state.len == 0
		assert c.headers.len == 0
		for _ in 0 .. 8 {
			c.params << ParamKV{
				key:   'id'
				value: '1'
			}
			c.headers << HeaderKV{
				key:   'X-A'
				value: '1'
			}
			c.state << StateKV{
				key:   'k'
				typ:   'int'
				value: unsafe { nil }
			}
		}
	}
	assert c.params.data == params_data
	assert c.params.cap == params_cap
	assert c.headers.data == headers_data
	assert c.headers.cap == headers_cap
	assert c.state.data == state_data
	assert c.state.cap == state_cap
}

fn test_accessors_on_a_context_without_a_request() {
	c := &Ctx{}
	assert c.path() == '', 'path() on an empty context must be empty'
	assert c.body_str() == '', 'body_str() on an empty context must be empty'
	assert c.query_string() == ''
	assert c.header(.accept) == ''
	assert c.raw_body().len == 0
	assert c.raw_header('x').len == 0
}

fn test_method_and_route_are_request_scoped() {
	mut c := fixture(path: '/api/users/7')
	c.method = .post
	c.route = '/api/users/{id}'
	assert c.method() == .post
	assert c.method().str() == 'POST'
	assert c.route() == '/api/users/{id}'
	c.reset()
	assert c.method() == .get, 'reset must clear the method'
	assert c.route() == '', 'reset must clear the matched route'
}

fn test_a_context_with_no_request_reports_a_get_with_no_route() {
	c := &Ctx{}
	assert c.method() == .get
	assert c.route() == ''
}
