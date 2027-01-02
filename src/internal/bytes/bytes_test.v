module bytes

fn appended_i64(n i64) string {
	mut out := []u8{}
	append_i64(mut out, n)
	return out.bytestr()
}

fn test_append_i64() {
	assert appended_i64(0) == '0'
	assert appended_i64(1) == '1'
	assert appended_i64(-1) == '-1'
	assert appended_i64(42) == '42'
	assert appended_i64(-9223372036854775808) == '-9223372036854775808'
	assert appended_i64(9223372036854775807) == '9223372036854775807'
	mut out := []u8{}
	push_string(mut out, 'value=')
	append_i64(mut out, -17)
	push_string(mut out, ';')
	assert out.bytestr() == 'value=-17;'
}

fn test_push_string() {
	mut out := []u8{}
	push_string(mut out, '')
	assert out.len == 0
	push_string(mut out, 'hello')
	push_string(mut out, ' ')
	push_string(mut out, 'world')
	assert out.bytestr() == 'hello world'
}
