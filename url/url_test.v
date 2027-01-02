module url

fn test_hex_val_decodes_both_cases() {
	assert hex_val(`0`) == 0
	assert hex_val(`9`) == 9
	assert hex_val(`a`) == 10
	assert hex_val(`f`) == 15
	assert hex_val(`A`) == 10
	assert hex_val(`F`) == 15
}

fn test_hex_val_returns_the_sentinel_for_a_non_digit() {
	assert hex_val(`g`) == 255
	assert hex_val(`/`) == 255
	assert hex_val(`%`) == 255
	assert hex_val(` `) == 255
}

fn test_hex_char_encodes_uppercase() {
	assert hex_char(0) == `0`
	assert hex_char(9) == `9`
	assert hex_char(10) == `A`
	assert hex_char(15) == `F`
}

fn test_percent_decode_path_keeps_a_plain_path() ! {
	assert percent_decode_path('/a/b.txt')? == '/a/b.txt'
	assert percent_decode_path('')? == ''
}

fn test_percent_decode_path_decodes_escapes() ! {
	assert percent_decode_path('/a%20b.txt')? == '/a b.txt'
	assert percent_decode_path('/%2e%2e/%41')? == '/../A'
	assert percent_decode_path('/a%2fb')? == '/a/b'
}

fn test_percent_decode_path_keeps_a_plus() ! {
	// A `+` means a space only in a query, never in a path.
	assert percent_decode_path('/a+b')? == '/a+b'
	assert percent_decode_path('/a%2Bb')? == '/a+b'
}

fn test_percent_decode_path_decodes_nul() ! {
	// The decoder does not judge what it produces; the path guard refuses this.
	assert percent_decode_path('/a%00b')? == '/a\x00b'
}

fn test_percent_decode_path_refuses_a_malformed_escape() {
	for raw in ['/a%zz', '/a%2', '/a%', '%'] {
		if decoded := percent_decode_path(raw) {
			assert false, '"${raw}" must be refused, got "${decoded}"'
		}
	}
}

fn test_append_url_encoded_keeps_the_unreserved_characters() {
	mut buf := []u8{}
	append_url_encoded(mut buf, 'a-Z_0.~', false)
	assert buf.bytestr() == 'a-Z_0.~', 'got "${buf.bytestr()}"'
}

fn test_append_url_encoded_escapes_the_reserved_ones() {
	mut buf := []u8{}
	append_url_encoded(mut buf, 'a b/c?d#e%', false)
	assert buf.bytestr() == 'a%20b%2Fc%3Fd%23e%25', 'got "${buf.bytestr()}"'
}

fn test_append_url_encoded_keeps_a_slash_for_a_wildcard() {
	mut buf := []u8{}
	append_url_encoded(mut buf, 'a/b c', true)
	assert buf.bytestr() == 'a/b%20c', 'got "${buf.bytestr()}"'
}

fn test_local_path_keeps_a_local_path() {
	for raw in ['/', '/dashboard', '/users?page=2', '/#top', '/a b', '/../x', '/a%2Fb'] {
		assert local_path(raw)? == raw, 'refused "${raw}"'
	}
}

fn test_local_path_refuses_a_non_local_value() {
	for raw in ['', 'dashboard', '//evil.com', '///evil.com', '/\\evil.com', '\\\\evil.com',
		'\\/evil.com', 'https://evil.com', 'javascript:alert(1)', '?page=2', ' //evil.com', '/a\\b',
		'/a\tb', '/a\r\nX-Injected: 1', '/a\x00b', '/a\x7fb'] {
		assert local_path(raw) == none, 'accepted "${raw}"'
	}
}

fn test_percent_decode_decodes_escapes_and_plus() {
	assert percent_decode('a%20b', false) == 'a b'
	assert percent_decode('a+b', true) == 'a b'
	assert percent_decode('a+b', false) == 'a+b'
	assert percent_decode('a%zz%2', true) == 'a%zz%2'
	assert percent_decode('', true) == ''
}

fn test_parse_query_keeps_wire_order_and_skips_empty_names() {
	parsed := parse_query('a=1&a=2&b=x+y&flag=&bad=%zz&=ignored')
	a := parsed['a'] or { []string{} }
	assert a == ['1', '2']
	assert (parsed['b'] or { []string{} }) == ['x y']
	assert (parsed['flag'] or { []string{} }) == ['']
	assert (parsed['bad'] or { []string{} }) == ['%zz']
	assert '' !in parsed
}

fn test_parse_int_is_strict_and_decodes_escapes() {
	assert parse_int('42', 32, false, false)? == 42
	assert parse_int('-9223372036854775808', 64, false, false)? == i64(-9223372036854775807) - 1
	assert parse_int('2147483648', 32, false, false) == none
	assert parse_int('1_0', 32, false, false) == none
	assert parse_int('%2D7', 32, true, false)? == -7
	assert parse_int('%2B7', 32, true, true)? == 7
	assert parse_int('+7', 32, true, true) == none
}

fn test_parse_uint_is_strict_and_bounds() {
	assert parse_uint('12', 32, false, false)? == 12
	assert parse_uint('4294967295', 32, false, false)? == 4294967295
	assert parse_uint('4294967296', 32, false, false) == none
	assert parse_uint('-1', 32, false, false) == none
	assert parse_uint('+1', 32, false, false) == none
	assert parse_uint('1_0', 32, false, false) == none
}

fn test_parse_float_is_finite_and_strict() {
	assert parse_float('1.5', 64, false, false)? == 1.5
	assert parse_float('1%2E5', 64, true, true)? == 1.5
	assert parse_float('1_0', 64, false, false) == none
	assert parse_float('NaN', 64, false, false) == none
	assert parse_float('1e40', 32, false, false) == none
}
