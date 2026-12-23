module json

fn quoted(s string) string {
	mut out := []u8{}
	append_string(mut out, s)
	return out.bytestr()
}

fn test_append_string_plain() {
	assert quoted('') == '""'
	assert quoted('hello') == '"hello"'
	assert quoted('café') == '"café"'
}

fn test_append_string_escapes() {
	assert quoted('a"b') == '"a\\"b"'
	assert quoted('a\\b') == '"a\\\\b"'
	assert quoted('a\nb') == '"a\\nb"'
	assert quoted('a\rb') == '"a\\rb"'
	assert quoted('a\tb') == '"a\\tb"'
	assert quoted('\x08\x0c') == '"\\b\\f"'
	assert quoted('\x01\x1f') == '"\\u0001\\u001f"'
	mut out := []u8{}
	push_prefix := 'x='
	out << push_prefix.bytes()
	append_string(mut out, 'ok')
	assert out.bytestr() == 'x="ok"'
}
