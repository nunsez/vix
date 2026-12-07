module vix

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

fn test_ctx_size() {
	assert sizeof(Ctx) <= 256
}

fn test_raw_request_size() {
	assert sizeof(RawRequest) == 5 * sizeof([]u8)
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
		},
	]
	assert c.param('slug') == 'a/b'
	assert c.param('name') == 'hello world'
	assert c.param('raw') == 'a+b', '`+` is not a space in a path segment'
	assert c.param('missing') == ''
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
		query: 'a=1&b=two%20words&c=&d=%2Fpath&e=a+b&na%6De=encoded&dup=first&dup=second'
	)
	assert c.query('a') == '1'
	assert c.query('b') == 'two words'
	assert c.query('c') == ''
	assert c.query('d') == '/path'
	assert c.query('e') == 'a b'
	assert c.query('name') == 'encoded', 'a percent-encoded key must match'
	assert c.query('dup') == 'first', 'the first value wins'
	assert c.query('missing') == ''
	assert c.query('') == '', 'an empty key is never matched'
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
	assert c.header('content-type') == 'text/plain'
	assert c.header('CONTENT-TYPE') == 'text/plain'
	assert c.header('x-token') == 'first', 'the first value wins'
	assert c.header('X-Empty') == ''
	assert c.header('missing') == ''
}

fn test_header_materialized_once() {
	mut c := fixture(path: '/x', headers: 'A: 1\r\nB: 2\r\n')
	assert c.headers.len == 0
	assert c.header('a') == '1'
	assert c.headers.len == 2
	assert c.header('b') == '2'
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
	assert c.header('a') == ''
	assert c.cookie('a') == ''
}
