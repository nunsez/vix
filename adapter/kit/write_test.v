module kit

import vix

// text_resp is a plain text response without a header block.
fn text_resp(s string) vix.Reply {
	return vix.Reply{
		body:         vix.Text{
			value: s
		}
		content_type: 'text/plain; charset=utf-8'
	}
}

// with_status returns `r` with another status.
fn with_status(r vix.Reply, code int) vix.Reply {
	mut out := r
	out.status = code
	return out
}

// ctx_of copies a response snapshot into a context, so a serializer test can call
// the writer with the shape the dispatcher produces.
fn ctx_of(response vix.Reply) vix.Ctx {
	mut c := vix.Ctx{}
	c.resp.status = response.status
	c.resp.body = response.body
	c.resp.content_type = response.content_type
	return c
}

// write_simple serializes an in-memory response whose headers live nowhere: the
// context carries the snapshot and an empty header block.
fn write_simple(mut out []u8, response vix.Reply, method []u8) {
	mut c := ctx_of(response)
	write_response(mut out, &c, method)
}

// head_cases is the shapes of head the serializer has to size: a plain response, a
// chunked stream, a closing response, the bodyless statuses, a status from the
// table and one outside it, and the file paths that carry an extra header.
fn head_cases() []Head {
	headers := 'Set-Cookie: a=1\r\n'.bytes()
	return [
		Head{
			status: 200
		},
		Head{
			status:       200
			content_type: 'text/plain'
			length:       5
		},
		Head{
			status:       201
			headers:      headers
			content_type: 'application/json'
			extra:        'X-Trace: abc\r\n'
			length:       12
		},
		Head{
			status:  200
			chunked: true
		},
		Head{
			status: 200
			length: 3
			close:  true
		},
		Head{
			status: 204
		},
		Head{
			status: 304
		},
		Head{
			status: 100
		},
		Head{
			status: 599
			length: 1
		},
		Head{
			status:        206
			content_range: 'bytes 0-3/10'
			length:        4
		},
		Head{
			status:       200
			date:         'Date: Thu, 01 Jan 1970 00:00:00 GMT\r\n'
			content_type: 'text/plain'
			length:       2
		},
	]
}

// test_head_size_is_the_bytes_put_head_writes is the memory-safety invariant of
// the serializer: a caller reserves `head_size` and then `put_head` writes without
// a bounds check, so a shape the sizer miscounts would write past the buffer. Every
// shape is sized, written into a buffer of exactly that size, and the offset has to
// land on the end.
fn test_head_size_is_the_bytes_put_head_writes() {
	for head in head_cases() {
		size := head_size(head)
		mut buf := []u8{len: size}
		end := unsafe { put_head(buf, 0, head) }
		assert end == size, 'status ${head.status} chunked ${head.chunked} close ${head.close}: expected ${size} bytes, got ${end}'
	}
}

// test_write_response_carries_no_header_with_a_line_break pins the end-to-end
// property: a value that would split the response never reaches the wire, because
// the core rejects it when the header is appended.
fn test_write_response_carries_no_header_with_a_line_break() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.append_header_custom('X-Bad', 'a\r\nInjected: 1') or {}
	c.resp.text('ok')
	write_response(mut out, &c, 'GET'.bytes())
	text := out.bytestr()
	assert !text.contains('Injected'), 'expected the line break to be rejected, got ${text}'
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a status line, got ${text}'
	assert text.ends_with('\r\n\r\nok'), 'expected the body, got ${text}'
}

fn test_write_response_writes_a_bytes_body() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.bytes(fn (mut out []u8) ! {
		out << 'hello '.bytes()
		out << 'bytes'.bytes()
	})!
	write_response(mut out, &c, 'GET'.bytes())
	text := out.bytestr()
	assert text.count('Content-Length') == 1, 'expected one Content-Length, got ${text}'
	assert text.ends_with('Content-Length: 11\r\n\r\nhello bytes'), 'expected the bytes body, got ${text}'
}

fn test_write_response_writes_the_binary_type_for_bytes() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.bytes(fn (mut out []u8) ! {
		out << 'raw'.bytes()
	})!
	write_response(mut out, &c, 'GET'.bytes())
	text := out.bytestr()
	assert text.contains('Content-Type: application/octet-stream\r\n'), 'expected the binary type, got ${text}'

	mut custom_out := []u8{}
	mut custom := vix.Ctx{}
	custom.resp.append_header(.content_type, 'application/x-custom')!
	custom.resp.bytes(fn (mut out []u8) ! {
		out << 'raw'.bytes()
	})!
	write_response(mut custom_out, &custom, 'GET'.bytes())
	custom_text := custom_out.bytestr()
	assert custom_text.contains('Content-Type: application/x-custom\r\n'), 'expected the handler type, got ${custom_text}'
	assert custom_text.count('Content-Type') == 1, 'expected one Content-Type, got ${custom_text}'
}

fn test_write_response_treats_a_lowercase_head_as_head() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.text('hello')
	write_response(mut out, &c, 'head'.bytes())
	text := out.bytestr()
	assert text.contains('Content-Length: 5\r\n'), 'expected the length, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body for lowercase head, got ${text}'
}

fn test_write_response_writes_content_length_once() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.append_header(.content_length, '99')!
	c.resp.text('hi')
	write_response(mut out, &c, 'GET'.bytes())
	text := out.bytestr()
	assert text.count('Content-Length') == 1, 'expected one Content-Length, got ${text}'
	assert text.ends_with('Content-Length: 2\r\n\r\nhi'), 'expected the real length, got ${text}'
}

fn test_write_response_keeps_the_length_but_not_the_body_for_head() {
	mut out := []u8{}
	write_simple(mut out, text_resp('hello'), 'HEAD'.bytes())
	text := out.bytestr()
	assert text.contains('Content-Length: 5\r\n'), 'expected the GET length, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body, got ${text}'
}

fn test_write_response_drops_a_borrowed_body_for_head_and_bodyless_statuses() {
	borrowed := 'borrowed'.bytes()
	for method in ['HEAD'.bytes(), 'GET'.bytes()] {
		for status in [200, 204, 205, 304] {
			mut c := vix.Ctx{}
			c.resp.status = status
			c.resp.bytes_view(borrowed)
			mut out := []u8{}
			write_response(mut out, &c, method)
			text := out.bytestr()
			if method == 'HEAD'.bytes() || status == 204 || status == 205 || status == 304 {
				assert !text.ends_with('borrowed'), '${method.bytestr()} ${status}: expected no body, got ${text}'
			} else {
				assert text.ends_with('\r\n\r\nborrowed'), 'GET ${status}: expected the borrowed body, got ${text}'
			}
		}
	}
}

fn test_write_response_omits_the_length_for_no_content() {
	mut out := []u8{}
	write_simple(mut out, with_status(text_resp(''), 204), 'GET'.bytes())
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 204 No Content\r\n'), 'expected 204, got ${text}'
	assert !text.contains('Content-Length'), 'expected no Content-Length, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body, got ${text}'
}

fn test_write_response_omits_the_length_for_informational_and_205() {
	for status in [100, 101, 199, 205] {
		mut out := []u8{}
		write_simple(mut out, with_status(text_resp('hello'), status), 'GET'.bytes())
		text := out.bytestr()
		assert !text.contains('Content-Length'), '${status}: expected no Content-Length, got ${text}'
		assert !text.contains('Transfer-Encoding'), '${status}: expected no Transfer-Encoding, got ${text}'
		assert text.ends_with('\r\n\r\n'), '${status}: expected no body, got ${text}'
	}
}

// test_write_response_drops_the_transport_headers proves the serializer owns framing
// and connection lifetime: a handler value for `Content-Length`,
// `Transfer-Encoding` or `Connection` never reaches the wire, so a response cannot
// carry two framings (a smuggling pair) or promise a lifetime the transport does
// not keep. The names are matched case-insensitively, like any header lookup.
fn test_write_response_drops_the_transport_headers() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.append_header(.transfer_encoding, 'chunked')!
	c.resp.append_header(.connection, 'close')!
	c.resp.append_header_custom('content-length', '99')!
	c.resp.text('hi')
	write_response(mut out, &c, 'GET'.bytes())
	text := out.bytestr()
	assert !text.contains('Transfer-Encoding'), 'expected no Transfer-Encoding, got ${text}'
	assert !text.contains('Connection'), 'expected no Connection, got ${text}'
	assert text.count('Content-Length') == 1, 'expected one Content-Length, got ${text}'
	assert text.ends_with('Content-Length: 2\r\n\r\nhi'), 'expected the real length, got ${text}'
}

// test_write_response_reuses_the_header_block_without_allocating pins the
// serializer's zero-allocation contract: the header block is copied as bytes, not
// converted to a string first.
fn test_write_response_reuses_the_header_block_without_allocating() {
	mut c := vix.Ctx{}
	c.resp.append_header_custom('X-Trace', 'abc')!
	c.resp.text('hello, world')
	method := 'GET'.bytes()
	mut out := []u8{cap: 256}
	write_response(mut out, &c, method)
	if gc_heap_usage().total_bytes == 0 {
		eprintln('skipping: the heap is not accounted in this build')
		return
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. 1000 {
		out.clear()
		write_response(mut out, &c, method)
	}
	after := gc_heap_usage().total_bytes
	assert after == before, 'write_response allocated ${after - before} bytes'
}

// test_date_cache_formats_and_caches pins the IMF-fixdate bytes and the cache
// contract: a second that is already cached returns the same line, and a new
// second rewrites it without allocating.
fn test_date_cache_formats_and_caches() {
	mut d := DateCache{}
	assert d.cached() == '', 'expected an empty cache before the first update'
	d.update(0)
	assert d.cached() == 'Date: Thu, 01 Jan 1970 00:00:00 GMT\r\n', 'unexpected epoch line: ${d.cached()}'
	d.update(0)
	assert d.cached() == 'Date: Thu, 01 Jan 1970 00:00:00 GMT\r\n'
	d.update_ms(1_700_000_000_000)
	assert d.cached() == 'Date: Tue, 14 Nov 2023 22:13:20 GMT\r\n', 'unexpected line: ${d.cached()}'
}

// test_write_response_dated_writes_the_transport_date proves the transport owns
// `Date`: the adapter's line reaches the wire, and a value the handler wrote is
// dropped rather than duplicated.
fn test_write_response_dated_writes_the_transport_date() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.append_header(.date, 'Mon, 01 Jan 2001 00:00:00 GMT')!
	c.resp.text('hi')
	write_response_dated(mut out, &c, 'GET'.bytes(), 'Date: Thu, 01 Jan 1970 00:00:00 GMT\r\n')
	text := out.bytestr()
	assert text.count('Date:') == 1, 'expected one Date, got ${text}'
	assert text.contains('Date: Thu, 01 Jan 1970 00:00:00 GMT\r\n'), 'expected the transport Date, got ${text}'
	assert !text.contains('2001'), 'expected the handler Date to be dropped, got ${text}'
}

// test_write_response_writes_a_zero_length_for_an_empty_body pins the case a
// response without an explicit body hits: the client must see `Content-Length: 0`,
// not a missing length that makes the body run to the end of the connection.
fn test_write_response_writes_a_zero_length_for_an_empty_body() {
	mut out := []u8{}
	write_simple(mut out, vix.Reply{}, 'GET'.bytes())
	assert out.bytestr().ends_with('Content-Length: 0\r\n\r\n'), 'expected a zero length, got ${out.bytestr()}'
}

// test_write_response_keeps_repeated_headers_in_order is the Set-Cookie contract:
// the header slice keeps duplicates in order, and the serializer must not collapse
// or reorder them.
fn test_write_response_keeps_repeated_headers_in_order() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.append_header(.set_cookie, 'a=1')!
	c.resp.append_header(.set_cookie, 'b=2')!
	write_response(mut out, &c, 'GET'.bytes())
	text := out.bytestr()
	assert text.contains('Set-Cookie: a=1\r\nSet-Cookie: b=2\r\n'), 'expected both cookies in order, got ${text}'
}

// test_write_response_matches_the_wire_bytes pins the exact bytes: the status line,
// the header order of the response, one Content-Length and the empty line before
// the body. A byte comparison catches a missing CRLF and a reordered header that a
// substring assertion would miss.
fn test_write_response_matches_the_wire_bytes() {
	mut out := []u8{}
	mut c := vix.Ctx{}
	c.resp.append_header(.content_type, 'text/plain; charset=utf-8')!
	c.resp.append_header_custom('X-Trace', 'abc')!
	c.resp.status = 201
	c.resp.body = vix.Text{
		value: 'hi'
	}
	c.resp.content_type = ''
	write_response(mut out, &c, 'GET'.bytes())
	expected := 'HTTP/1.1 201 Created\r\n' +
		'Content-Type: text/plain; charset=utf-8\r\n' +
		'X-Trace: abc\r\n' +
		'Content-Length: 2\r\n' +
		'\r\n' +
		'hi'
	assert out.bytestr() == expected, 'expected:\n${expected}\ngot:\n${out.bytestr()}'
}

// test_write_response_appends_to_the_connection_buffer proves the writer appends at
// the current length: the Linux backend reuses one write buffer for every response
// of a pipelined connection, so overwriting it would drop the earlier response.
fn test_write_response_appends_to_the_connection_buffer() {
	mut out := []u8{}
	out << 'earlier'.bytes()
	write_simple(mut out, text_resp('ok'), 'GET'.bytes())
	text := out.bytestr()
	assert text.starts_with('earlierHTTP/1.1 200 OK\r\n'), 'expected the earlier bytes to survive, got ${text}'
	assert text.ends_with('\r\n\r\nok'), 'expected the body last, got ${text}'
}

fn test_write_response_answers_an_unknown_status_with_a_generic_phrase() {
	mut out := []u8{}
	write_simple(mut out, with_status(text_resp('x'), 599), 'GET'.bytes())
	assert out.bytestr().starts_with('HTTP/1.1 599 Unknown\r\n'), 'expected a generic phrase, got ${out.bytestr()}'
}

// test_put_decimal covers the hand-rolled integer formatting: the zero case, the
// carry across a digit, a negative number and the 32-bit limits whose magnitude
// does not fit in a signed int.
@[assert_continues]
fn test_put_decimal() {
	cases := [
		DecimalCase{0, '0'},
		DecimalCase{7, '7'},
		DecimalCase{10, '10'},
		DecimalCase{99, '99'},
		DecimalCase{100, '100'},
		DecimalCase{12345, '12345'},
		DecimalCase{-1, '-1'},
		DecimalCase{-100, '-100'},
		DecimalCase{-2147483648, '-2147483648'},
		DecimalCase{2147483647, '2147483647'},
	]
	for c in cases {
		mut buf := []u8{len: 32}
		end := unsafe { put_decimal(buf, 0, c.input) }
		assert end == c.expected.len, '${c.input}: expected ${c.expected.len} bytes, got ${end}'
		got := buf[..end].bytestr()
		assert got == c.expected, '${c.input}: expected "${c.expected}", got "${got}"'
		assert decimal_len(c.input) == c.expected.len, '${c.input}: expected decimal_len ${c.expected.len}, got ${decimal_len(c.input)}'
	}
}

struct DecimalCase {
	input    int
	expected string
}

// test_has_header covers the block scan the `Content-Type` policy runs: a name
// matches only at the start of a line, only when it is the whole name, and only
// when a colon follows it.
@[assert_continues]
fn test_has_header() {
	cases := [
		HeaderCase{'X-Trace: abc\r\n', 'X-Trace', true},
		HeaderCase{'x-trace: abc\r\n', 'X-Trace', true},
		HeaderCase{'X-Trace: abc\r\n', 'x-trace', true},
		HeaderCase{'Host: x\r\nX-Trace: abc\r\n', 'X-Trace', true},
		HeaderCase{'X-Trace: abc\r\n', 'X-Trac', false},
		HeaderCase{'X-Trace: abc\r\n', 'X-Tracex', false},
		HeaderCase{'X-Trace: abc\r\n', 'Host', false},
		HeaderCase{'', 'X-Trace', false},
	]
	for c in cases {
		got := has_header(c.input.bytes(), c.name)
		assert got == c.expected, '${c.input}: expected ${c.expected} for ${c.name}, got ${got}'
	}
}

// test_resolve_content_type picks the value the serializer writes: the response's
// own type, then nothing when the block already carries one, then the caller's
// default.
fn test_resolve_content_type() {
	block := 'Content-Type: text/html\r\n'.bytes()
	assert resolve_content_type(block, 'text/plain', 'fallback') == 'text/plain', 'expected the response type'
	assert resolve_content_type(block, '', 'fallback') == '', 'expected the block to keep its type'
	assert resolve_content_type([]u8{}, '', 'fallback') == 'fallback', 'expected the fallback'
}

struct HeaderCase {
	input    string
	name     string
	expected bool
}

fn test_plan_file_resolves_slices_and_request_ranges() {
	mut c := vix.Ctx{}
	c.resp.status = 200
	file := vix.File{
		path:  'x'
		range: vix.FileRange{
			offset: 2
			length: 4
		}
	}
	plan := plan_file(&c, &vix.RawRequest{ method: 'GET'.bytes() }, &file, 10)!
	assert plan.status == 200
	assert plan.start == 2
	assert plan.length == 4
	assert plan.content_range == ''
	assert plan.accept_ranges
	assert file_headers(plan) == 'Accept-Ranges: bytes\r\n'

	open := vix.File{
		path:  'x'
		range: vix.FileRange{
			offset: 7
		}
	}
	open_plan := plan_file(&c, &vix.RawRequest{ method: 'GET'.bytes() }, &open, 10)!
	assert open_plan.start == 7
	assert open_plan.length == 3

	// A request range is relative to the handler-selected slice.
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=1-3\r\n'.bytes()
	}
	partial := plan_file(&c, raw, &file, 10)!
	assert partial.status == 206
	assert partial.start == 3
	assert partial.length == 3
	assert partial.content_range == 'bytes 1-3/4'
	assert file_headers(partial) == 'Accept-Ranges: bytes\r\n'

	c.resp.status = 206
	handler_206 := plan_file(&c, &vix.RawRequest{ method: 'GET'.bytes() }, &file, 10)!
	assert handler_206.status == 206
	assert handler_206.content_range == 'bytes 2-5/10'

	c.resp.status = 200
	unsat := plan_file(&c, &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=99-\r\n'.bytes()
	}, &file, 10)!
	assert unsat.status == 416
	assert unsat.length == 0
	assert unsat.unsatisfiable
	assert unsat.content_range == 'bytes */4'

	stale := plan_file(&c, &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=1-3\r\nIf-Range: "v1"\r\n'.bytes()
	}, &file, 10)!
	assert stale.status == 200
	assert stale.start == 2
	assert stale.length == 4
}

fn test_plan_file_respects_a_handler_accept_ranges_header() {
	mut c := vix.Ctx{}
	c.resp.append_header(.accept_ranges, 'none')!
	file := vix.File{
		path: 'x'
	}
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=1-3\r\n'.bytes()
	}
	plan := plan_file(&c, raw, &file, 10)!
	assert plan.status == 200, 'Accept-Ranges: none must leave the request range unanswered'
	assert plan.length == 10
	assert !plan.accept_ranges, 'the handler header must not be duplicated'
	assert file_headers(plan) == ''

	mut c2 := vix.Ctx{}
	c2.resp.append_header(.accept_ranges, 'bytes')!
	plan2 := plan_file(&c2, raw, &file, 10)!
	assert plan2.status == 206
	assert !plan2.accept_ranges
}

fn test_plan_file_rejects_invalid_bounds() {
	mut c := vix.Ctx{}
	raw := &vix.RawRequest{ method: 'GET'.bytes() }
	bad := [
		vix.FileRange{
			offset: -1
			length: 1
		},
		vix.FileRange{
			offset: 0
			length: -2
		},
		vix.FileRange{
			offset: 11
			length: 1
		},
		vix.FileRange{
			offset: 6
			length: 5
		},
	]
	for range in bad {
		file := vix.File{
			path:  'x'
			range: range
		}
		if _ := plan_file(&c, raw, &file, 10) {
			assert false, 'expected range ${range.offset}/${range.length} to be rejected'
		}
	}
	// An empty slice at the end of the file is valid.
	empty := vix.File{
		path:  'x'
		range: vix.FileRange{
			offset: 10
			length: 0
		}
	}
	plan := plan_file(&c, raw, &empty, 10)!
	assert plan.status == 200
	assert plan.start == 10
	assert plan.length == 0
}

fn test_plan_file_ignores_malformed_ranges_and_non_get_methods() {
	mut c := vix.Ctx{}
	file := vix.File{
		path: 'x'
	}
	empty_raw := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=garbage\r\n'.bytes()
	}
	empty_plan := plan_file(&c, empty_raw, &file, 0)!
	assert empty_plan.status == 200, 'expected malformed Range on an empty file to be ignored'
	assert empty_plan.length == 0

	post_raw := &vix.RawRequest{
		method:  'POST'.bytes()
		headers: 'Range: bytes=1-3\r\n'.bytes()
	}
	post_plan := plan_file(&c, post_raw, &file, 10)!
	assert post_plan.status == 200, 'expected Range on POST to be ignored'
	assert post_plan.length == 10
}

fn test_plan_file_keeps_a_handler_chosen_416_body() {
	mut c := vix.Ctx{}
	c.resp.status = 416
	file := vix.File{
		path: 'x'
	}
	plan := plan_file(&c, &vix.RawRequest{ method: 'GET'.bytes() }, &file, 10)!
	assert plan.status == 416
	assert !plan.unsatisfiable
	assert plan.length == 10
	assert plan.content_range == ''
}

fn test_plan_file_rejects_an_empty_handler_206() {
	mut c := vix.Ctx{}
	c.resp.status = 206
	file := vix.File{
		path:  'x'
		range: vix.FileRange{
			offset: 5
			length: 0
		}
	}
	if _ := plan_file(&c, &vix.RawRequest{ method: 'GET'.bytes() }, &file, 10) {
		assert false, 'expected an empty 206 range to be rejected'
	}
}
