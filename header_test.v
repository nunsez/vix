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
	assert out[1].value == 'two '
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
	assert find_cookie('a=1; b=two%20words; c=3', 'a')? == '1'
	assert find_cookie('a=1; b=two%20words; c=3', 'b')? == 'two%20words'
	assert find_cookie('a=1; b=two%20words; c=3', 'c')? == '3'
	assert find_cookie('a = 1 ;b=2', 'a')? == '1'
	assert find_cookie('a=1;b=2', 'b')? == '2'
	assert find_cookie('token=b=c', 'token')? == 'b=c'
	assert find_cookie('a=1;', 'a')? == '1'
}

fn test_find_cookie_missing() {
	if v := find_cookie('a=1; b=2', 'missing') {
		assert false, 'unexpected value ${v}'
	}
	if v := find_cookie('', 'a') {
		assert false, 'unexpected value ${v}'
	}
	if v := find_cookie('flag; a=1', 'flag') {
		assert false, 'a cookie without a value is absent, got ${v}'
	}
}
