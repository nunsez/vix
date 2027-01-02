module vix

fn test_split_headers_crlf() {
	mut out := []HeaderKV{}
	split_headers('Host: example.com\r\nAccept: text/html\r\n'.bytes(), mut out)
	assert out.len == 2
	assert out[0].key == 'Host'
	assert out[0].value == 'example.com'
	assert out[1].key == 'Accept'
	assert out[1].value == 'text/html'
}

fn test_split_headers_lf_and_spaces() {
	mut out := []HeaderKV{}
	split_headers('X-A:one\nX-B: \t two \n'.bytes(), mut out)
	assert out.len == 2
	assert out[0].value == 'one'
	assert out[1].value == 'two'
}

fn test_split_headers_skips_junk() {
	mut out := []HeaderKV{}
	split_headers('no-colon-here\r\nX-Empty:\r\n: value\r\nX-Ok: 1\r\n'.bytes(), mut out)
	assert out.len == 2
	assert out[0].key == 'X-Empty'
	assert out[0].value == ''
	assert out[1].key == 'X-Ok'
}

fn test_split_headers_empty_block() {
	mut out := []HeaderKV{}
	split_headers(''.bytes(), mut out)
	assert out.len == 0
}

fn test_find_cookie() {
	assert find_cookie_bytes('a=1; b=two%20words; c=3'.bytes(), 'a')?.bytestr() == '1'
	assert find_cookie_bytes('a=1; b=two%20words; c=3'.bytes(), 'b')?.bytestr() == 'two%20words'
	assert find_cookie_bytes('a=1; b=two%20words; c=3'.bytes(), 'c')?.bytestr() == '3'
	assert find_cookie_bytes('a = 1 ;b=2'.bytes(), 'a')?.bytestr() == '1'
	assert find_cookie_bytes('a=1;b=2'.bytes(), 'b')?.bytestr() == '2'
	assert find_cookie_bytes('token=b=c'.bytes(), 'token')?.bytestr() == 'b=c'
	assert find_cookie_bytes('a=1;'.bytes(), 'a')?.bytestr() == '1'
}

fn test_find_cookie_missing() {
	if v := find_cookie_bytes('a=1; b=2'.bytes(), 'missing') {
		assert false, 'unexpected value ${v.bytestr()}'
	}
	if v := find_cookie_bytes([]u8{}, 'a') {
		assert false, 'unexpected value ${v.bytestr()}'
	}
	if v := find_cookie_bytes('flag; a=1'.bytes(), 'flag') {
		assert false, 'a cookie without a value is absent, got ${v.bytestr()}'
	}
}

fn test_find_raw_header() {
	raw := 'Host: example.com\r\nX-Token: first\r\nx-token: second\r\nX-Empty:\r\n'.bytes()
	assert find_raw_header(raw, 'host')? == 'example.com'.bytes()
	assert find_raw_header(raw, 'X-TOKEN')? == 'first'.bytes(), 'the first value wins'
	assert find_raw_header(raw, 'x-empty')? == []u8{}
	if v := find_raw_header(raw, 'missing') {
		assert false, 'expected no value, got ${v}'
	}
}

fn test_find_raw_header_skips_junk() {
	raw := 'no-colon-here\r\n: value\r\nX-Ok: \t1 \r\n'.bytes()
	assert find_raw_header(raw, 'x-ok')? == '1'.bytes(), 'trailing whitespace is not part of the value'
}

fn test_find_raw_header_trims_trailing_ows() {
	raw := 'X-Space: value   \r\nX-Tab:\tvalue\t \r\nX-Empty: \t\r\n'.bytes()
	assert find_raw_header(raw, 'x-space')? == 'value'.bytes()
	assert find_raw_header(raw, 'x-tab')? == 'value'.bytes()
	assert find_raw_header(raw, 'x-empty')? == []u8{}
}

fn test_fold_eq() {
	assert fold_eq('Content-Type'.bytes(), 'content-type')
	assert fold_eq('x-token'.bytes(), 'X-TOKEN')
	assert !fold_eq('x-token'.bytes(), 'x-tokens'), 'a longer name must not match'
	assert !fold_eq('x-token'.bytes(), 'x-toke'), 'a shorter name must not match'
	assert !fold_eq('x-token'.bytes(), 'x_t0ken')
}

struct HeaderNameCase {
	name     HeaderName
	expected string
}

const header_name_cases = [
	HeaderNameCase{.accept, 'Accept'},
	HeaderNameCase{.accept_encoding, 'Accept-Encoding'},
	HeaderNameCase{.accept_ranges, 'Accept-Ranges'},
	HeaderNameCase{.access_control_allow_credentials, 'Access-Control-Allow-Credentials'},
	HeaderNameCase{.access_control_allow_headers, 'Access-Control-Allow-Headers'},
	HeaderNameCase{.access_control_allow_methods, 'Access-Control-Allow-Methods'},
	HeaderNameCase{.access_control_allow_origin, 'Access-Control-Allow-Origin'},
	HeaderNameCase{.access_control_expose_headers, 'Access-Control-Expose-Headers'},
	HeaderNameCase{.access_control_max_age, 'Access-Control-Max-Age'},
	HeaderNameCase{.access_control_request_headers, 'Access-Control-Request-Headers'},
	HeaderNameCase{.access_control_request_method, 'Access-Control-Request-Method'},
	HeaderNameCase{.allow, 'Allow'},
	HeaderNameCase{.authorization, 'Authorization'},
	HeaderNameCase{.cache_control, 'Cache-Control'},
	HeaderNameCase{.connection, 'Connection'},
	HeaderNameCase{.content_encoding, 'Content-Encoding'},
	HeaderNameCase{.content_length, 'Content-Length'},
	HeaderNameCase{.content_range, 'Content-Range'},
	HeaderNameCase{.content_security_policy, 'Content-Security-Policy'},
	HeaderNameCase{.content_type, 'Content-Type'},
	HeaderNameCase{.cookie, 'Cookie'},
	HeaderNameCase{.date, 'Date'},
	HeaderNameCase{.etag, 'ETag'},
	HeaderNameCase{.host, 'Host'},
	HeaderNameCase{.if_modified_since, 'If-Modified-Since'},
	HeaderNameCase{.if_none_match, 'If-None-Match'},
	HeaderNameCase{.if_range, 'If-Range'},
	HeaderNameCase{.last_modified, 'Last-Modified'},
	HeaderNameCase{.location, 'Location'},
	HeaderNameCase{.origin, 'Origin'},
	HeaderNameCase{.permissions_policy, 'Permissions-Policy'},
	HeaderNameCase{.range, 'Range'},
	HeaderNameCase{.referer, 'Referer'},
	HeaderNameCase{.referrer_policy, 'Referrer-Policy'},
	HeaderNameCase{.retry_after, 'Retry-After'},
	HeaderNameCase{.set_cookie, 'Set-Cookie'},
	HeaderNameCase{.strict_transport_security, 'Strict-Transport-Security'},
	HeaderNameCase{.transfer_encoding, 'Transfer-Encoding'},
	HeaderNameCase{.user_agent, 'User-Agent'},
	HeaderNameCase{.vary, 'Vary'},
	HeaderNameCase{.www_authenticate, 'WWW-Authenticate'},
	HeaderNameCase{.x_content_type_options, 'X-Content-Type-Options'},
	HeaderNameCase{.x_frame_options, 'X-Frame-Options'},
]

fn test_request_header() {
	raw := 'Host: example.com\r\nRange: bytes=0-9\r\n'.bytes()
	assert request_header(raw, 'range') == 'bytes=0-9'
	assert request_header(raw, 'HOST') == 'example.com'
	assert request_header(raw, 'missing') == ''
}

@[assert_continues]
fn test_header_name_spelling() {
	for case in header_name_cases {
		assert case.name.str() == case.expected, '${case.name}: expected ${case.expected}, got ${case.name.str()}'
	}
}
