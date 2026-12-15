module jsondoc

struct RoundTripCase {
	input    string
	expected string
}

const round_trip_cases = [
	RoundTripCase{'{"a":[1,2.0]}', '{"a":[1,2.0]}'},
	RoundTripCase{'{"i":1,"f":1.0,"e":1e5,"n":-0.5}', '{"i":1,"f":1.0,"e":1e5,"n":-0.5}'},
	RoundTripCase{' { "a" : [ ] , "b" : { } } ', '{"a":[],"b":{}}'},
	RoundTripCase{'["\\u0041rena","x\\u0041","a\\/b"]', '["Arena","xA","a/b"]'},
	RoundTripCase{'["say \\"hi\\"","back\\\\slash","line\\nbreak"]', '["say \\"hi\\"","back\\\\slash","line\\nbreak"]'},
	RoundTripCase{'["\\u0000","\\u001f","\\u007f"]', '["\\u0000","\\u001f","\x7f"]'},
	RoundTripCase{'{"\\u0041":1,"\\u0000":2}', '{"A":1,"\\u0000":2}'},
	RoundTripCase{'["\\ud83d\\ude80"]', '["🚀"]'},
]

fn test_document_owns_its_values() {
	mut src := '{"a":1.5,"s":"plain","e":"x\\u0041"}'.bytes()
	doc := parse(src)!
	src[0] = `[`
	assert doc.encode() == '{"a":1.5,"s":"plain","e":"xA"}'
}

fn test_parse_and_encode_round_trip() {
	for c in round_trip_cases {
		doc := parse(c.input.bytes()) or {
			assert false, '${c.input}: expected a document, got error ${err.msg()}'
			continue
		}
		assert doc.encode() == c.expected, '${c.input}: expected ${c.expected}, got ${doc.encode()}'
	}
}

struct BadCase {
	input    string
	expected string
}

const bad_cases = [
	BadCase{'', 'an empty document'},
	BadCase{'{} {}', 'trailing bytes'},
	BadCase{'[1,]', 'a trailing comma'},
	BadCase{'{"a":}', 'a missing value'},
	BadCase{'{"a":1,}', 'a trailing object comma'},
	BadCase{'01', 'a leading zero'},
	BadCase{'1.', 'a fraction without digits'},
	BadCase{'.5', 'a number without an integer part'},
	BadCase{'"unterminated', 'an unclosed string'},
	BadCase{'"line\nbreak"', 'an unescaped control byte'},
	BadCase{'"\\x"', 'an unknown escape'},
	BadCase{'"\\ud800"', 'a lone surrogate'},
	BadCase{'tru', 'a short literal'},
	BadCase{'NaN', 'a non-JSON literal'},
]

@[assert_continues]
fn test_parse_rejects_invalid_json() {
	for c in bad_cases {
		if _ := parse(c.input.bytes()) {
			assert false, '${c.expected}: expected an error, got a document'
		}
	}
}

fn test_parse_bounds_nesting_depth() {
	ok := '['.repeat(max_depth) + ']'.repeat(max_depth)
	doc := parse(ok.bytes()) or {
		assert false, 'nesting at max_depth: expected a document, got ${err.msg()}'
		return
	}
	assert doc.root().kind() == .array

	deep := '['.repeat(max_depth + 1) + ']'.repeat(max_depth + 1)
	if _ := parse(deep.bytes()) {
		assert false, 'nesting past max_depth: expected an error, got a document'
	}
}

fn test_value_reads_objects_and_arrays() {
	doc := parse('{"a":[1,2,3],"b":{"x":true},"s":"hello"}'.bytes())!
	root := doc.root()
	assert root.kind() == .object
	assert root.len() == 3
	assert root.key(0) == 'a'
	assert root.key(1) == 'b'
	assert root.key(2) == 's'

	arr := root.value(0)
	assert arr.kind() == .array
	assert arr.len() == 3
	assert arr.at(0).kind() == .number
	assert arr.at(2).kind() == .number

	obj := root.value(1)
	assert obj.kind() == .object
	assert obj.len() == 1
	assert obj.key(0) == 'x'
	assert obj.value(0).kind() == .boolean

	str := root.value(2)
	assert str.kind() == .string
	assert str.len() == 5
	assert str.kind() == .string
}

fn test_value_swap_reorders_an_array_in_place() {
	doc := parse('{"a":[1,2,3],"b":{"x":[4,5]}}'.bytes())!
	root := doc.root()
	mut arr := root.value(0)
	arr.swap(0, 2)
	assert doc.encode() == '{"a":[3,2,1],"b":{"x":[4,5]}}'

	mut obj := root.value(1)
	mut inner := obj.value(0)
	inner.swap(0, 1)
	assert doc.encode() == '{"a":[3,2,1],"b":{"x":[5,4]}}'
}
