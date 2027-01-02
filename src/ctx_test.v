module vix

import os
import strconv
import time
import math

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
		source:  BodySource(Buffered{
			data: f.body.bytes()
		})
	}
	return Ctx{
		req: Request{
			raw: raw
		}
	}
}

fn testsuite_begin() {
	if os.args.len == 2 {
		match os.args[1] {
			expired_probe_body {
				mut c := fixture(path: '/x', body: 'hello')
				c.req.expired = true
				println(c.req.body_str()!.len)
				exit(0)
			}
			expired_probe_header {
				mut c := fixture(path: '/x', headers: 'X-Token: t\r\n')
				c.req.expired = true
				println(c.req.raw_header('x-token').len)
				exit(0)
			}
			else {}
		}
	}
}

fn test_ctx_size() {
	// The context is two named halves: the request carries the borrowed data and
	// the response carries the body and the header block. A new field has to be
	// paid for here, and the halves must tile the context without padding. The
	// parsed form pointer moved the budget from 384 to 392, the reusable response
	// body buffer from 400 to 448, removing the heap scope took it to 440; the
	// borrowed `BytesView` carries its pointer and length inside `Body`. A ranged
	// `File` adds 16 bytes to the largest `Body` variant, so the context is 456.
	assert sizeof(Ctx) == 456
	assert sizeof(Request) == 264
	assert sizeof(Ctx) == sizeof(Request) + sizeof(Response)
}

// test_clear_after_response_drops_the_request_and_keeps_the_guard pins the
// adapter contract: after a response is serialized the context keeps no body,
// cached string, borrowed slice or raw pointer, while the expiry guard stays armed.
fn test_clear_after_response_drops_the_request_and_keeps_the_guard() {
	mut c := Ctx{}
	c.req.raw = &RawRequest{}
	c.req.method = .post
	c.req.route = '/large'
	c.req.cached_path = '/large?x=1'
	c.req.cached_body = 'x'.repeat(4096)
	c.req.params << ParamKV{
		key:   'id'
		value: '1'
	}
	c.req.headers << HeaderKV{
		key:   'Host'
		value: 'example.com'
	}
	c.req.state << StateKV{
		key:   'user'
		typ:   'User'
		value: unsafe { nil }
	}
	c.resp.headers << 'X-Test: yes\r\n'.bytes()
	c.resp.text('x'.repeat(4096))
	c.resp.status = 201
	c.resp.takeover = .detach
	c.clear_after_response()
	assert c.req.expired
	assert isnil(c.req.raw)
	assert c.req.method == .get
	assert c.req.route == '' && c.req.cached_path == '' && c.req.cached_body == ''
	assert c.req.params.len == 0 && c.req.headers.len == 0 && c.req.state.len == 0
	assert c.resp.headers.len == 0 && c.resp.body_buf.len == 0
	assert c.resp.status == 200 && c.resp.content_type == ''
	assert c.resp.takeover == .none
	body := c.resp.body
	if body is Text {
		assert body.value == ''
	} else {
		assert false, 'clear_after_response must reset the body to Text'
	}
}

fn test_raw_request_size() {
	// Four borrowed slices, the body source, the header count the adapter
	// supplies, the clock reading the transport took, the peer address, the two
	// body flags, the read count, the temp files a streamed form spilled, the
	// connection a handler may take away and the per-lane scratch store pointer.
	// `BodySource` is a sumtype, so it is 16-byte aligned inside the struct, and
	// the `Conn` interface value costs 16 bytes per worker.
	assert sizeof(RawRequest) == 384
	assert sizeof(BodySource) == 56
}

fn test_param_table() {
	mut c := fixture(path: '/x')
	c.req.params = [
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
	assert c.req.param('slug') == 'a/b'
	assert c.req.param('name') == 'hello world'
	assert c.req.param('raw') == 'a+b', '`+` is not a space in a path segment'
	assert c.req.param('tail') == 'xA', 'an escape at the end of the value must be decoded'
	assert c.req.param('missing') == ''
}

fn test_param_returns_a_copy() {
	mut c := fixture(path: '/x')
	c.req.params = [
		ParamKV{
			key:   'id'
			value: '42'
		},
	]
	got := c.req.param('id')
	assert got == '42'
	unsafe {
		assert got.str != c.req.params[0].value.str, 'param() must copy, not alias the stored value'
	}
}

fn test_param_i32_strict() {
	mut c := fixture(path: '/x')
	c.req.params = [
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
	assert c.req.param_i32('id')! == 42
	assert c.req.param_i64('big')! == i64(9223372036854775807)
	mut failed := false
	c.req.param_i32('bad') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_path'
	}
	assert failed, "'12abc' must be an error, not 12"
	failed = false
	c.req.param_i32('missing') or { failed = true }
	assert failed, 'a missing parameter must be an error'
	failed = false
	c.req.param_i32('huge') or { failed = true }
	assert failed, 'an overflowing value must be an error'
}

fn test_query_table() {
	mut c := fixture(
		path:  '/x'
		query: 'a=1&b=two%20words&c=&d=%2Fpath&e=a+b&na%6De=encoded&dup=first&dup=second&tail=x%41'
	)
	assert c.req.query('a') == '1'
	assert c.req.query('b') == 'two words'
	assert c.req.query('c') == ''
	assert c.req.query('d') == '/path'
	assert c.req.query('e') == 'a b'
	assert c.req.query('name') == 'encoded', 'a percent-encoded key must match'
	assert c.req.query('dup') == 'first', 'the first value wins'
	assert c.req.query('tail') == 'xA', 'an escape at the end of the value must be decoded'
	assert c.req.query('missing') == ''
	assert c.req.query('') == '', 'an empty key is never matched'
}

fn test_query_returns_a_copy() {
	mut c := fixture(path: '/x', query: 'a=1')
	got := c.req.query('a')
	assert got == '1'
	raw := find_query_value(c.req.raw.query, 'a') or {
		assert false, 'the fixture must contain the value'
		return
	}
	unsafe {
		assert got.str != raw.data, 'query() must copy, not alias the borrowed query'
	}
}

fn test_query_encoded_key_case() {
	mut c := fixture(path: '/x', query: 'na%6De=y&na%6de=z')
	assert c.req.query('name') == 'y', 'hex digits are case-insensitive'
}

fn test_query_malformed_escape_stays_literal() {
	mut c := fixture(path: '/x', query: 'q=%zz&r=%2')
	assert c.req.query('q') == '%zz'
	assert c.req.query('r') == '%2'
}

fn test_query_i32_strict() {
	mut c := fixture(path: '/x', query: 'page=2&bad=12abc&empty=')
	assert c.req.query_i32('page')! == 2
	mut failed := false
	c.req.query_i32('bad') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_query'
	}
	assert failed, "'12abc' must be an error, not 12"
	failed = false
	c.req.query_i32('empty') or { failed = true }
	assert failed, 'an empty value must be an error'
	failed = false
	c.req.query_i32('missing') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_query'
	}
	assert failed, 'a missing parameter must be an error'
}

// strict_parse_expected is the strict decimal oracle: strconv.parse_int clamps
// signed overflow for values that still fit in u64, which the accessors must
// reject, and accepts underscores, which base 10 rejects.
fn strict_parse_expected(s string, bits int) !i64 {
	if s.contains_u8(`_`) {
		return error('underscore')
	}
	return strconv.common_parse_int(s, 10, bits, true, true)
}

fn test_query_i32_matches_strconv() {
	cases := [
		'plain=42',
		'zero=0',
		'neg=-7',
		'plus=%2B1',
		'plus_raw=+1',
		'encoded=%31%32%33',
		'encoded_sign=%2D9',
		'bad=12abc',
		'underscore=1_0',
		'empty=',
		'trailing=1%20',
		'malformed=%zz',
		'short_escape=%2',
		'nul=%00',
		'max=2147483647',
		'over=2147483648',
		'min=-2147483648',
		'under=-2147483649',
		'leading=00042',
		'double_sign=--1',
		'sign_only=+',
		'neg_zero=-0',
	]
	for q in cases {
		mut c := fixture(path: '/x', query: q)
		key := q.all_before('=')
		decoded := c.req.query(key)
		if expected := strict_parse_expected(decoded, 32) {
			assert c.req.query_i32(key)! == i32(expected), '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.query_i32(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_query'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected'
		}
	}
}

fn test_query_i64_matches_strconv() {
	cases := [
		'max=9223372036854775807',
		'over=9223372036854775808',
		'min=-9223372036854775808',
		'under=-9223372036854775809',
		'encoded_min=%2D9223372036854775808',
		'plus=%2B7',
		'raw_plus=+7',
		'bad=12abc',
		'empty=',
		'nul=%00',
	]
	for q in cases {
		mut c := fixture(path: '/x', query: q)
		key := q.all_before('=')
		decoded := c.req.query(key)
		if expected := strict_parse_expected(decoded, 64) {
			assert c.req.query_i64(key)! == expected, '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.query_i64(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_query'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected'
		}
	}
}

fn test_query_i32_first_duplicate_wins() {
	mut c := fixture(path: '/x', query: 'n=1&n=2')
	assert c.req.query_i32('n')! == 1
	mut empty := fixture(path: '/x', query: 'n=&n=2')
	mut failed := false
	empty.req.query_i32('n') or { failed = true }
	assert failed, 'the first empty value must win over a later value'
}

fn test_param_i32_matches_strconv() {
	cases := [
		['id', '42'],
		['neg', '-7'],
		['plus', '+7'],
		['encoded', '%31%32'],
		['encoded_plus', '%2B7'],
		['raw_plus', '+7'],
		['bad', '12abc'],
		['underscore', '1_0'],
		['empty', ''],
		['over', '2147483648'],
		['min', '-2147483648'],
		['under', '-2147483649'],
		['malformed', '%zz'],
		['nul', '%00'],
	]
	for pair in cases {
		key := pair[0]
		mut c := fixture(path: '/x')
		c.req.params = [
			ParamKV{
				key:   key
				value: pair[1]
			},
		]
		decoded := c.req.param(key)
		if expected := strict_parse_expected(decoded, 32) {
			assert c.req.param_i32(key)! == i32(expected), '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.param_i32(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_path'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected'
		}
	}
}

fn test_param_i64_matches_strconv() {
	cases := [
		['max', '9223372036854775807'],
		['over', '9223372036854775808'],
		['min', '-9223372036854775808'],
		['under', '-9223372036854775809'],
		['encoded_min', '%2D9223372036854775808'],
		['bad', '12abc'],
		['empty', ''],
	]
	for pair in cases {
		key := pair[0]
		mut c := fixture(path: '/x')
		c.req.params = [
			ParamKV{
				key:   key
				value: pair[1]
			},
		]
		decoded := c.req.param(key)
		if expected := strict_parse_expected(decoded, 64) {
			assert c.req.param_i64(key)! == expected, '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.param_i64(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_path'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected'
		}
	}
}

// strict_parse_uint_expected mirrors strconv.parse_uint and rejects underscores
// explicitly, as base 10 does.
fn strict_parse_uint_expected(s string, bits int) !u64 {
	if s.contains_u8(`_`) {
		return error('underscore')
	}
	return strconv.parse_uint(s, 10, bits)
}

fn test_query_u32_u64_match_strconv() {
	cases := [
		'zero=0',
		'plain=42',
		'max32=4294967295',
		'over32=4294967296',
		'max64=18446744073709551615',
		'over64=18446744073709551616',
		'neg=-1',
		'plus=%2B1',
		'raw_plus=+1',
		'encoded=%31%32',
		'bad=12abc',
		'underscore=1_0',
		'empty=',
		'nul=%00',
		'sign_only=+',
	]
	for q in cases {
		mut c := fixture(path: '/x', query: q)
		key := q.all_before('=')
		decoded := c.req.query(key)
		if expected := strict_parse_uint_expected(decoded, 32) {
			assert c.req.query_u32(key)! == u32(expected), '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.query_u32(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_query'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected as u32'
		}
		if expected := strict_parse_uint_expected(decoded, 64) {
			assert c.req.query_u64(key)! == expected, '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.query_u64(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_query'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected as u64'
		}
	}
}

fn test_param_u32_u64_match_strconv() {
	cases := [
		['max32', '4294967295'],
		['over32', '4294967296'],
		['max64', '18446744073709551615'],
		['over64', '18446744073709551616'],
		['neg', '-1'],
		['plus', '+7'],
		['encoded', '%31%32'],
		['bad', '12abc'],
		['empty', ''],
	]
	for pair in cases {
		key := pair[0]
		mut c := fixture(path: '/x')
		c.req.params = [
			ParamKV{
				key:   key
				value: pair[1]
			},
		]
		decoded := c.req.param(key)
		if expected := strict_parse_uint_expected(decoded, 32) {
			assert c.req.param_u32(key)! == u32(expected), '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.param_u32(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_path'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected as u32'
		}
		if expected := strict_parse_uint_expected(decoded, 64) {
			assert c.req.param_u64(key)! == expected, '${key}: decoded ${decoded}'
		} else {
			mut failed := false
			c.req.param_u64(key) or {
				failed = true
				assert err is HttpError
				assert err.status == 400
				assert err.code == 'invalid_path'
			}
			assert failed, '${key}: decoded ${decoded} must be rejected as u64'
		}
	}
}

fn test_query_f32_f64_match_strconv() {
	cases := [
		'plain=1.5',
		'neg=-2.5e3',
		'plus=%2B1.5',
		'raw_plus=+1.5',
		'encoded=%31%2E%35',
		'exp=1e-3',
		'nan=nan',
		'inf=-inf',
		'bad=1.2x',
		'underscore=1_0.5',
		'empty=',
		'nul=%00',
	]
	for q in cases {
		mut c := fixture(path: '/x', query: q)
		key := q.all_before('=')
		decoded := c.req.query(key)
		if decoded != '' && !decoded.contains_u8(`_`) {
			if expected := strconv.atof64(decoded) {
				if math.is_finite(expected) {
					got := c.req.query_f64(key) or {
						assert false, '${key}: decoded ${decoded} must parse'
						return
					}
					assert got == expected, '${key}: decoded ${decoded}'
				} else {
					mut failed := false
					c.req.query_f64(key) or { failed = true }
					assert failed, '${key}: non-finite ${decoded} must be rejected'
				}
			} else {
				mut failed := false
				c.req.query_f64(key) or { failed = true }
				assert failed, '${key}: decoded ${decoded} must be rejected'
			}
		} else {
			mut failed := false
			c.req.query_f64(key) or { failed = true }
			assert failed, '${key}: decoded ${decoded} must be rejected'
		}
	}
	// f32 rejects values that overflow f32 even when they fit in f64.
	over := fixture(path: '/x', query: 'x=1e39')
	mut failed := false
	over.req.query_f32('x') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_query'
	}
	assert failed, '1e39 must be rejected as f32'
	ok := fixture(path: '/x', query: 'x=%33.4028234e38')
	assert ok.req.query_f32('x')! == f32(3.4028234e38)
}

fn test_param_f32_f64_match_strconv() {
	cases := [
		['plain', '1.5'],
		['neg', '-2.5e3'],
		['plus', '+1.5'],
		['encoded', '%31%2E%35'],
		['bad', '1.2x'],
		['underscore', '1_0.5'],
		['empty', ''],
		['over', '1e39'],
		['nan', 'nan'],
		['inf', '-inf'],
	]
	for pair in cases {
		key := pair[0]
		mut c := fixture(path: '/x')
		c.req.params = [
			ParamKV{
				key:   key
				value: pair[1]
			},
		]
		decoded := c.req.param(key)
		if decoded != '' && !decoded.contains_u8(`_`) {
			if expected := strconv.atof64(decoded) {
				if math.is_finite(expected) {
					got := c.req.param_f64(key) or {
						assert false, '${key}: decoded ${decoded} must parse'
						return
					}
					assert got == expected, '${key}: decoded ${decoded}'
				} else {
					mut failed := false
					c.req.param_f64(key) or { failed = true }
					assert failed, '${key}: non-finite ${decoded} must be rejected'
				}
			} else {
				mut failed := false
				c.req.param_f64(key) or { failed = true }
				assert failed, '${key}: decoded ${decoded} must be rejected'
			}
		} else {
			mut failed := false
			c.req.param_f64(key) or { failed = true }
			assert failed, '${key}: decoded ${decoded} must be rejected'
		}
	}
	mut over := fixture(path: '/x')
	over.req.params = [
		ParamKV{
			key:   'x'
			value: '1e39'
		},
	]
	mut failed := false
	over.req.param_f32('x') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_path'
	}
	assert failed, '1e39 must be rejected as f32'
}

fn test_integer_accessors_allocate_nothing() {
	if !has_collector() {
		return
	}
	mut c := fixture(path: '/x', query: 'a=13&b=42&f=1.5')
	c.req.params = [
		ParamKV{
			key:   'id'
			value: '42'
		},
	]
	mut sink := 0
	for _ in 0 .. 100 {
		sink += int(c.req.query_i32('a') or { 0 })
		sink += int(c.req.query_i64('a') or { 0 })
		sink += int(c.req.query_u32('a') or { 0 })
		sink += int(c.req.query_u64('a') or { 0 })
		sink += int(c.req.query_f64('f') or { 0 })
		sink += int(c.req.param_i32('id') or { 0 })
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	for _ in 0 .. 10_000 {
		sink += int(c.req.query_i32('a') or { 0 })
		sink += int(c.req.query_i32('b') or { 0 })
		sink += int(c.req.query_i64('a') or { 0 })
		sink += int(c.req.query_u32('a') or { 0 })
		sink += int(c.req.query_u64('a') or { 0 })
		sink += int(c.req.query_f32('f') or { 0 })
		sink += int(c.req.query_f64('f') or { 0 })
		sink += int(c.req.param_i32('id') or { 0 })
		sink += int(c.req.param_i64('id') or { 0 })
		sink += int(c.req.param_u32('id') or { 0 })
		sink += int(c.req.param_u64('id') or { 0 })
		sink += int(c.req.param_f32('id') or { 0 })
		sink += int(c.req.param_f64('id') or { 0 })
	}
	after := gc_heap_usage().total_bytes
	assert sink > 0
	assert after == before, 'typed accessors allocated ${after - before} bytes'
}

fn test_query_string() {
	mut c := fixture(path: '/x', query: 'a=1&b=two%20words')
	assert c.req.query_string() == 'a=1&b=two%20words'
	empty := fixture(path: '/x')
	assert empty.req.query_string() == ''
}

fn test_header_case_and_duplicates() {
	mut c := fixture(
		path:    '/x'
		headers: 'Content-Type: text/plain\r\nX-Token: first\r\nx-token: second\r\nX-Empty:\r\n'
	)
	assert c.req.header(.content_type) == 'text/plain'
	assert c.req.header_custom('CONTENT-TYPE') == 'text/plain'
	assert c.req.header_custom('x-token') == 'first', 'the first value wins'
	assert c.req.header_custom('X-Empty') == ''
	assert c.req.header_custom('missing') == ''
}

fn test_header_enum_matches_custom() {
	mut c := fixture(path: '/x', headers: 'Authorization: Bearer t\r\nUser-Agent: curl\r\n')
	assert c.req.header(.authorization) == 'Bearer t'
	assert c.req.header_custom('authorization') == c.req.header(.authorization)
	assert c.req.header_custom('AUTHORIZATION') == c.req.header(.authorization)
	assert c.req.header(.user_agent) == 'curl'
	assert c.req.header(.host) == '', 'an absent header is an empty string, not an error'
}

fn test_header_lookup_does_not_materialize() {
	mut c := fixture(path: '/x', headers: 'A: 1\r\nB: 2\r\n')
	assert c.req.headers.len == 0
	assert c.req.header_custom('a') == '1'
	assert c.req.headers.len == 0, 'header_custom() must copy one value, not the block'
	assert c.req.header_custom('b') == '2'
	assert c.req.headers.len == 0
}

fn test_headers_materialized_once() {
	mut c := fixture(path: '/x', headers: 'A: 1\r\nB: 2\r\n')
	assert c.req.headers.len == 0
	assert c.req.headers().len == 2
	assert c.req.header_custom('b') == '2', 'a materialized list must not stop the lookup'
	assert c.req.headers.len == 2, 'header() must not drop a materialized list'
	assert c.req.headers().len == 2
}

fn test_cookie() {
	mut c := fixture(path: '/x', headers: 'Cookie: a=1; b=two%20words; c=3\r\nX-Other: 4\r\n')
	assert c.req.cookie('a') == '1'
	assert c.req.cookie('b') == 'two%20words', 'cookie values are not percent-decoded'
	assert c.req.cookie('c') == '3'
	assert c.req.cookie('missing') == ''
}

fn test_cookie_opt_distinguishes_absent_and_empty() {
	mut c := fixture(path: '/x', headers: 'Cookie: a=1; empty=; spaced = v ; tab\t=\t x \t\r\n')
	assert c.req.cookie_opt('a') or { panic('a is present') } == '1'
	assert c.req.cookie_opt('empty') or { panic('empty is present') } == ''
	assert c.req.cookie_opt('spaced') or { panic('spaced is present') } == 'v'
	assert c.req.cookie_opt('tab') or { panic('tab is present') } == 'x'
	assert c.req.cookie_opt('missing') == none
	assert c.req.cookie('missing') == ''
}

fn test_path_and_body_cached() {
	mut c := fixture(path: '/a/b', body: 'hello')
	assert c.req.path() == '/a/b'
	assert c.req.path() == '/a/b'
	assert c.req.body_str()! == 'hello'
	assert c.req.body_str()! == 'hello'
}

fn test_nil_raw_is_safe() {
	mut c := Ctx{}
	assert c.req.query('a') == ''
	assert c.req.query_string() == ''
	assert c.req.param('a') == ''
	assert c.req.header_custom('a') == ''
	assert c.req.cookie('a') == ''
	assert c.req.body_str()! == ''
	assert c.req.raw_header('a').len == 0
}

fn test_raw_header_is_borrowed() {
	raw := &RawRequest{
		path:    '/x'.bytes()
		headers: 'Content-Type: text/plain\r\nX-Token: first\r\nx-token: second\r\n'.bytes()
	}
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	assert c.req.raw_header('x-token') == 'first'.bytes(), 'the first value wins'
	assert c.req.raw_header('CONTENT-TYPE') == 'text/plain'.bytes()
	assert c.req.raw_header('missing').len == 0
	assert c.req.headers.len == 0, 'raw_header() must not materialize []HeaderKV'
}

fn test_raw_accessors_panic_after_the_request() {
	body_result := os.exec([os.executable(), expired_probe_body])
	assert body_result.exit_code != 0
	assert body_result.output.contains('vix: body_str() called after the request ended'), body_result.output
	header_result := os.exec([os.executable(), expired_probe_header])
	assert header_result.exit_code != 0
	assert header_result.output.contains('vix: raw_header() called after the request ended'), header_result.output
}

// has_collector reports whether a GC-managed heap exists to measure: with
// `-gc none` there is none, so the allocation measurements below are
// meaningless there.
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
		sink += c.req.path().len
	}
	return sink
}

@[noinline]
fn body_handler(path string, body string, n int) int {
	mut sink := 0
	for _ in 0 .. n {
		mut c := fixture(path: path, body: body)
		sink += c.req.body_str() or { '' }.len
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
	c.req.app_ptr = app
	c.req.params << ParamKV{
		key:   'id'
		value: '7'
	}
	c.req.state << StateKV{
		key:   'k'
		typ:   'int'
		value: unsafe { nil }
	}
	assert c.req.header_custom('x-a') == '1'
	assert c.req.path() == '/x'
	assert c.req.body_str()! == 'hello'
	c.req.expired = true

	c.reset()

	assert c.req.params.len == 0
	assert c.req.state.len == 0
	assert c.req.headers.len == 0
	assert c.req.cached_path == ''
	assert c.req.cached_body == ''
	assert !c.req.path_ready
	assert !c.req.body_ready
	assert !c.req.headers_ready
	assert !c.req.expired, 'reset() must re-arm the expiry guard'
	assert c.req.app_ptr == app, 'app_ptr is per-process and survives a reset'
	assert c.req.param('id') == ''
	assert c.req.header_custom('x-a') == '1', 'headers are rebuilt from the raw block, which the adapter owns'
	assert c.req.headers.len == 0, 'the lookup borrows and does not fill the backing slice'
	assert c.req.headers().len == 1
}

// test_reset_reuses_backing_arrays proves "clear, never reallocate" the way the
// contract can actually be checked: the slices keep their data pointer and
// capacity across 100k resets, so the reuse path allocates nothing.
fn test_reset_reuses_backing_arrays() {
	mut c := fixture(path: '/x', headers: 'X-A: 1\r\n')
	for _ in 0 .. 8 {
		c.req.params << ParamKV{
			key:   'id'
			value: '1'
		}
		c.req.headers << HeaderKV{
			key:   'X-A'
			value: '1'
		}
		c.req.state << StateKV{
			key:   'k'
			typ:   'int'
			value: unsafe { nil }
		}
	}
	params_data, params_cap := c.req.params.data, c.req.params.cap
	headers_data, headers_cap := c.req.headers.data, c.req.headers.cap
	state_data, state_cap := c.req.state.data, c.req.state.cap
	for _ in 0 .. 100_000 {
		c.reset()
		assert c.req.params.len == 0
		assert c.req.state.len == 0
		assert c.req.headers.len == 0
		for _ in 0 .. 8 {
			c.req.params << ParamKV{
				key:   'id'
				value: '1'
			}
			c.req.headers << HeaderKV{
				key:   'X-A'
				value: '1'
			}
			c.req.state << StateKV{
				key:   'k'
				typ:   'int'
				value: unsafe { nil }
			}
		}
	}
	assert c.req.params.data == params_data
	assert c.req.params.cap == params_cap
	assert c.req.headers.data == headers_data
	assert c.req.headers.cap == headers_cap
	assert c.req.state.data == state_data
	assert c.req.state.cap == state_cap
}

fn test_accessors_on_a_context_without_a_request() {
	c := &Ctx{}
	assert c.req.path() == '', 'path() on an empty context must be empty'
	assert c.req.body_str()! == '', 'body_str() on an empty context must be empty'
	assert c.req.query_string() == ''
	assert c.req.header(.accept) == ''
	assert c.req.body_str()! == ''
	assert c.req.raw_header('x').len == 0
}

fn test_method_and_route_are_request_scoped() {
	mut c := fixture(path: '/api/users/7')
	c.req.method = .post
	c.req.route = '/api/users/{id}'
	assert c.req.method() == .post
	assert c.req.method().str() == 'POST'
	assert c.req.route() == '/api/users/{id}'
	c.reset()
	assert c.req.method() == .get, 'reset must clear the method'
	assert c.req.route() == '', 'reset must clear the matched route'
}

fn test_a_context_with_no_request_reports_a_get_with_no_route() {
	c := &Ctx{}
	assert c.req.method() == .get
	assert c.req.route() == ''
}

fn test_shorten_deadline_narrows_the_budget() {
	mut c := Ctx{}
	c.req.deadline = time.sys_mono_now() + u64(30 * time.second)
	left := c.req.shorten_deadline(5 * time.second)
	assert left <= 5 * time.second, 'expected at most 5s, got ${left}'
	assert left > 4 * time.second, 'expected about 5s, got ${left}'
	assert c.req.remaining() <= left, 'expected remaining() to report the narrowed budget'
}

fn test_shorten_deadline_never_extends() {
	mut c := Ctx{}
	c.req.deadline = time.sys_mono_now() + u64(2 * time.second)
	left := c.req.shorten_deadline(30 * time.second)
	assert left <= 2 * time.second, 'expected the earlier deadline to win, got ${left}'
	assert left > time.second, 'expected about 2s, got ${left}'
}

fn test_shorten_deadline_leaves_an_expired_request_expired() {
	mut c := Ctx{}
	c.req.deadline = time.sys_mono_now() - 1
	assert c.req.shorten_deadline(30 * time.second) == 0
	assert c.req.timed_out(), 'a shortened expired request must stay expired'
	assert c.req.remaining() == 0
}

fn test_shorten_deadline_sets_a_deadline_on_a_request_without_one() {
	mut c := Ctx{}
	assert c.req.deadline == 0
	assert c.req.shorten_deadline(5 * time.second) > 4 * time.second
	assert c.req.deadline != 0, 'expected the request to get a deadline'
	assert c.req.shorten_deadline(0) > 4 * time.second, 'a non-positive duration must change nothing'
	assert c.req.shorten_deadline(-time.second) > 4 * time.second, 'a negative duration must change nothing'
}

fn test_target_keeps_the_raw_path_and_query() {
	mut c := fixture(path: '/x', query: 'a=1&b=two%20words')
	assert c.req.target() == '/x?a=1&b=two%20words'
	mut plain := fixture(path: '/x')
	assert plain.req.target() == '/x', 'an empty query is not a target'
	mut bare := fixture(path: '/x', query: '')
	assert bare.req.target() == '/x'
}

fn test_target_of_a_context_without_a_request() {
	mut c := Ctx{}
	assert c.req.target() == ''
}
