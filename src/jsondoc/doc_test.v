module jsondoc

import strings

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

fn test_doc_reuses_its_buffers() {
	mut doc := Doc{}
	doc.parse('{"a":[1,2,3],"s":"x\\u0041","n":1.5}'.bytes())!
	nodes_cap := doc.nodes.cap
	kids_cap := doc.kids.cap
	strs_cap := doc.strs.cap
	doc.parse('{"b":true}'.bytes())!
	assert doc.nodes.cap >= nodes_cap
	assert doc.kids.cap >= kids_cap
	assert doc.strs.cap >= strs_cap
	assert doc.encode() == '{"b":true}'
}

fn test_enc_len_matches_the_encoded_length() {
	for c in round_trip_cases {
		doc := parse(c.input.bytes())!
		assert doc.enc_len == c.expected.len, '${c.input}: expected ${c.expected.len}, got ${doc.enc_len}'
		assert doc.encode().len == doc.enc_len
	}
	doc := parse('{"a":[1,2,3]}'.bytes())!
	mut root := doc.root()
	mut arr := root.value(0)
	arr.swap(0, 2)
	assert doc.encode().len == doc.enc_len
}

fn test_doc_grows_for_a_larger_document_and_keeps_the_capacities() {
	mut doc := Doc{}
	doc.parse('{"a":[1,2]}'.bytes())!
	nodes_cap := doc.nodes.cap
	kids_cap := doc.kids.cap
	tmp_cap := doc.tmp.cap
	strs_cap := doc.strs.cap

	mut sb := strings.new_builder(4096)
	sb.write_string('[')
	for i in 0 .. 100 {
		if i > 0 {
			sb.write_string(',')
		}
		sb.write_string('{"key":"line\\n${i}","n":${i}}')
	}
	sb.write_string(']')
	big := sb.str()
	doc.parse(big.bytes())!
	big_nodes := doc.nodes.cap
	big_kids := doc.kids.cap
	big_tmp := doc.tmp.cap
	big_strs := doc.strs.cap
	assert big_nodes > nodes_cap
	assert big_kids > kids_cap
	assert big_tmp > tmp_cap
	assert big_strs > strs_cap
	assert doc.root().kind() == .array
	assert doc.root().len() == 100
	assert doc.encode().len > 0

	doc.parse('{"a":[1,2]}'.bytes())!
	assert doc.nodes.cap >= big_nodes
	assert doc.kids.cap >= big_kids
	assert doc.tmp.cap >= big_tmp
	assert doc.strs.cap >= big_strs
	assert doc.encode() == '{"a":[1,2]}'

	// A failed parse clears the document but still keeps those buffers.
	mut failed := false
	doc.parse('[1,]'.bytes()) or { failed = true }
	assert failed
	assert doc.encode() == ''
	assert doc.nodes.cap >= big_nodes
	assert doc.kids.cap >= big_kids
	assert doc.tmp.cap >= big_tmp
	assert doc.strs.cap >= big_strs
}

fn test_doc_reset_keeps_buffers_and_clears_the_document() {
	mut doc := Doc{}
	doc.parse('{"a":[1,2,3]}'.bytes())!
	nodes_cap := doc.nodes.cap
	kids_cap := doc.kids.cap
	doc.reset()
	assert doc.nodes.len == 0
	assert doc.kids.len == 0
	assert doc.strs.len == 0
	assert doc.nodes.cap >= nodes_cap
	assert doc.kids.cap >= kids_cap
	assert doc.encode() == ''
}

fn test_failed_parse_leaves_an_empty_document() {
	mut doc := Doc{}
	doc.parse('{"a":1}'.bytes())!
	mut failed := false
	doc.parse('[1,]'.bytes()) or { failed = true }
	assert failed
	assert doc.nodes.len == 0
	assert doc.encode() == ''
	doc.parse('{"b":2}'.bytes())!
	assert doc.encode() == '{"b":2}'
}

fn test_encode_append_appends_to_the_buffer() {
	doc := parse('{"a":[1,2]}'.bytes())!
	mut out := 'prefix'.bytes()
	doc.encode_append(mut out)
	assert out.bytestr() == 'prefix{"a":[1,2]}'
}

fn test_reused_doc_parses_and_encodes_without_allocation() {
	if gc_heap_usage().total_bytes == 0 {
		return
	}
	body := '{"a":[1,2,3],"s":"line\\nbreak","t":"x\\u0041","n":-0.5,"b":true,"z":null}'.bytes()
	mut doc := Doc{}
	mut out := []u8{cap: 512}
	// Grow every buffer first; the measured loop then has nothing left to allocate.
	doc.parse(body)!
	out.clear()
	doc.encode_append(mut out)
	before := gc_heap_usage().total_bytes
	for _ in 0 .. 100 {
		doc.parse(body)!
		mut root := doc.root()
		mut arr := root.value(0)
		arr.swap(0, 2)
		out.clear()
		doc.encode_append(mut out)
	}
	after := gc_heap_usage().total_bytes
	assert after == before
}
