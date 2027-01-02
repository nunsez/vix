module http1

import strings
import vix

// The parser tests drive `parse_request` over a buffer that holds the whole
// request, and the incremental pieces — `HeadScan` and `Chunked` — over a buffer
// that grows one byte at a time, which is the shape a connection loop gives them.

const simple_request = 'GET /hello?name=vix HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\n\r\n'

const chunked_request = 'POST /body HTTP/1.1\r\nHost: example.com\r\nTransfer-Encoding: chunked\r\n\r\n' +
	'5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: 1\r\n\r\n'

// limits_with builds a complete limit set, because a zero field is a limit of zero
// and not a default: the core fills the defaults in `configure`, a test does not.
fn limits_with(body i64, headers int, header_size int) vix.Limits {
	return vix.Limits{
		max_body_size:    body
		max_header_count: headers
		max_header_size:  header_size
	}
}

fn default_limits() vix.Limits {
	return limits_with(1 << 20, 100, 64 << 10)
}

fn body_of(raw vix.RawRequest) string {
	return match raw.source {
		vix.Buffered { raw.source.data.bytestr() }
		else { '' }
	}
}

// refused_status parses `text` and returns the status of the failure, or 0 when the
// request parsed. A failure that is not an `HttpError` is -1, because the connection
// loop can only answer a status it was given.
// must_head scans the head of a test fixture, which must be complete.
fn must_head(buf []u8, mut raw vix.RawRequest, limits vix.Limits) HeadScan {
	mut scan := new_head_scan()
	code := scan.feed(buf, mut raw, limits)
	assert code == head_complete, 'the fixture head is malformed or incomplete: ${code}'
	return scan
}

// must_parse is parse_request for a test.
fn must_parse(buf []u8, mut raw vix.RawRequest, limits vix.Limits) int {
	got := parse_request(buf, mut raw, limits) or {
		panic('the fixture request is malformed: ${err}')
		return -1
	}
	return got
}

fn refused_status(text string, limits vix.Limits) int {
	buf := text.bytes()
	mut raw := vix.RawRequest{}
	parse_request(buf, mut raw, limits) or {
		if err is vix.HttpError {
			return err.status
		}
		return -1
	}
	return 0
}

fn forty_headers() string {
	mut sb := strings.new_builder(1024)
	sb.write_string('GET /big HTTP/1.1\r\nHost: example.com\r\n')
	for i in 0 .. 39 {
		sb.write_string('X-Probe-${i}: value-${i}\r\n')
	}
	sb.write_string('\r\n')
	return sb.str()
}

fn test_the_head_is_borrowed_from_the_buffer() {
	mut buf := simple_request.bytes()
	mut raw := vix.RawRequest{}
	consumed := must_parse(buf, mut raw, default_limits())
	assert consumed == buf.len
	assert raw.method.bytestr() == 'GET'
	assert raw.path.bytestr() == '/hello'
	assert raw.query.bytestr() == 'name=vix'
	assert raw.headers.bytestr() == 'Host: example.com\r\nAccept: */*\r\n'
	assert raw.header_count == 2
	assert body_of(raw) == ''
	// Every slice is a view of the buffer, not a copy: a byte changed in the buffer
	// after the parse shows up in the field that borrows it.
	buf[5] = `X`
	assert raw.path.bytestr() == '/Xello'
	buf[0] = `P`
	assert raw.method.bytestr() == 'PET'
}

fn test_a_target_without_a_query_has_an_empty_one() {
	buf := 'GET /only HTTP/1.1\r\nHost: a\r\n\r\n'.bytes()
	mut raw := vix.RawRequest{}
	must_parse(buf, mut raw, default_limits())
	assert raw.path.bytestr() == '/only'
	assert raw.query.len == 0
}

fn test_forty_headers() {
	text := forty_headers()
	buf := text.bytes()
	mut raw := vix.RawRequest{}
	consumed := must_parse(buf, mut raw, default_limits())
	assert consumed == buf.len
	assert raw.header_count == 40
	assert raw.headers.bytestr().contains('X-Probe-38: value-38\r\n')
	assert raw.headers.len == buf.len - 2 - 'GET /big HTTP/1.1\r\n'.len
}

fn test_a_content_length_body() {
	buf := 'POST /save HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello'.bytes()
	mut raw := vix.RawRequest{}
	consumed := must_parse(buf, mut raw, default_limits())
	assert consumed == buf.len
	assert body_of(raw) == 'hello'
	assert raw.body_length() == 5
}

fn test_a_chunked_body_is_decoded_in_place() {
	buf := chunked_request.bytes()
	mut raw := vix.RawRequest{}
	consumed := must_parse(buf, mut raw, default_limits())
	assert consumed == buf.len
	assert body_of(raw) == 'hello world'
	// The framing is gone from the bytes the handler reads, and the trailers are
	// dropped with it.
	assert raw.source is vix.Buffered
	assert !buf.bytestr().contains(';ext=1')
}

fn test_two_pipelined_requests() {
	text := simple_request + 'POST /save HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc'
	buf := text.bytes()
	mut first := vix.RawRequest{}
	one := must_parse(buf, mut first, default_limits())
	mut second := vix.RawRequest{}
	two := must_parse(buf[one..], mut second, default_limits())
	assert one + two == buf.len
	assert first.path.bytestr() == '/hello'
	assert body_of(first) == ''
	assert second.path.bytestr() == '/save'
	assert body_of(second) == 'abc'
}

fn test_a_chunked_body_survives_one_byte_reads() {
	buf := chunked_request.bytes()
	mut raw := vix.RawRequest{}
	head := must_head(buf, mut raw, default_limits())
	mut chunked := new_chunked(head.body_at)
	for have in head.body_at + 1 .. buf.len + 1 {
		chunked = chunk_feed(chunked, buf[..have], default_limits()) or {
			panic('the body is malformed: ${err}')
			return
		}
		if chunked.stage == .done {
			break
		}
	}
	assert chunked.stage == .done, 'the body never ended'
	assert chunked.write - chunked.start == 'hello world'.len
	assert buf[chunked.start..chunked.write].bytestr() == 'hello world'
}

fn test_the_head_resumes_across_reads() {
	text := 'GET /hello HTTP/1.1\r\nHost: a\r\nX-Long: ${'v'.repeat(200)}\r\n\r\n'
	buf := text.bytes()
	mut whole := vix.RawRequest{}
	want := must_head(buf, mut whole, default_limits())
	mut scan := new_head_scan()
	mut raw := vix.RawRequest{}
	mut code := head_need_more
	for size in 1 .. buf.len + 1 {
		code = scan.feed(buf[..size], mut raw, default_limits())
		assert code >= 0, 'the head is malformed: ${code}'
		if code == head_complete {
			break
		}
	}
	assert code == head_complete, 'the head never ended'
	assert scan.body_at == want.body_at
	assert scan.body_at == buf.len
	assert scan.count == want.count
	assert raw.method.bytestr() == 'GET'
	assert raw.headers.bytestr() == whole.headers.bytestr()
}

fn test_http_10_closes_unless_it_asks_to_stay() {
	mut raw := vix.RawRequest{}
	buf := 'GET / HTTP/1.0\r\nHost: a\r\n\r\n'.bytes()
	head := must_head(buf, mut raw, default_limits())
	assert head.close
	mut kept := vix.RawRequest{}
	keep_buf := 'GET / HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\n\r\n'.bytes()
	keep := must_head(keep_buf, mut kept, default_limits())
	assert !keep.close
}

fn test_connection_close_is_read_from_the_head() {
	mut raw := vix.RawRequest{}
	buf := 'GET / HTTP/1.1\r\nHost: a\r\nConnection: upgrade, close\r\n\r\n'.bytes()
	head := must_head(buf, mut raw, default_limits())
	assert head.close
}

fn test_repeated_connection_headers_are_combined() {
	mut close_raw := vix.RawRequest{}
	close_buf := 'GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nConnection: keep-alive\r\n\r\n'.bytes()
	close_head := must_head(close_buf, mut close_raw, default_limits())
	assert close_head.close, 'close in any Connection header must close the connection'

	mut keep_raw := vix.RawRequest{}
	keep_buf := 'GET / HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\nConnection: foo\r\n\r\n'.bytes()
	keep_head := must_head(keep_buf, mut keep_raw, default_limits())
	assert !keep_head.close, 'keep-alive in any Connection header must survive another header'

	mut both_raw := vix.RawRequest{}
	both_buf := 'GET / HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\nConnection: close\r\n\r\n'.bytes()
	both_head := must_head(both_buf, mut both_raw, default_limits())
	assert both_head.close, 'close must win over keep-alive'
}

fn test_a_bare_lf_is_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\nX: 1\r\n\r\n', default_limits()) == 400
}

fn test_a_header_without_a_colon_is_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nno colon here\r\n\r\n',
		default_limits()) == 400
}

fn test_a_folded_header_is_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\n continued\r\n\r\n',
		default_limits()) == 400
}

fn test_whitespace_before_the_colon_is_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nContent-Length : 3\r\n\r\nabc',
		default_limits()) == 400
}

fn test_a_content_length_beside_a_transfer_encoding_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n',
		default_limits()) == 400
}

fn test_two_content_lengths_that_disagree_are_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\nabc',
		default_limits()) == 400
}

fn test_a_repeated_content_length_is_accepted() {
	buf := 'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\nabc'.bytes()
	mut raw := vix.RawRequest{}
	must_parse(buf, mut raw, default_limits())
	assert body_of(raw) == 'abc'
}

fn test_an_unknown_version_is_refused() {
	assert refused_status('GET / HTTP/2.0\r\nHost: a\r\n\r\n', default_limits()) == 505
	assert refused_status('GET / HTTP/1.1junk\r\nHost: a\r\n\r\n', default_limits()) == 505
}

fn test_a_malformed_content_length_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n',
		default_limits()) == 400
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 12abc\r\n\r\n',
		default_limits()) == 400
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999\r\n\r\n',
		default_limits()) == 413
}

fn test_an_overflowing_content_length_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 46116860184273879040\r\n\r\n',
		default_limits()) == 413
}

fn test_an_overflowing_chunk_size_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n10000000000000000\r\n',
		default_limits()) == 400
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\n',
		default_limits()) == 400
}

fn test_a_transfer_encoding_that_is_not_chunked_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip\r\n\r\n',
		default_limits()) == 501
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked, gzip\r\n\r\n',
		default_limits()) == 501
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n',
		default_limits()) == 501
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n',
		default_limits()) == 501
}

fn test_a_truncated_chunked_body_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel',
		default_limits()) == 400
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n',
		default_limits()) == 400
}

fn test_a_chunk_without_a_crlf_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcX\r\n0\r\n\r\n',
		default_limits()) == 400
}

fn test_a_chunk_size_line_without_digits_is_refused() {
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nabc\r\n0\r\n\r\n',
		default_limits()) == 400
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n3x\r\nabc\r\n0\r\n\r\n',
		default_limits()) == 400
}

fn test_an_incomplete_head_is_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\n', default_limits()) == 400
	assert refused_status('', default_limits()) == 400
}

fn test_trailers_count_against_the_header_limits() {
	count_limits := limits_with(1 << 20, 3, 64 << 10)
	one := 'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-A: 1\r\n\r\n'
	two := 'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-A: 1\r\nX-B: 2\r\n\r\n'
	assert refused_status(one, count_limits) == 0, 'the first trailer fits the count budget'
	assert refused_status(two, count_limits) == 431, 'a trailer over the count budget must be refused'
	size_limits := limits_with(1 << 20, 100, 48)
	assert refused_status(one, size_limits) == 0, 'the first trailer fits the size budget'
	big := 'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-A: ${'a'.repeat(100)}\r\n\r\n'
	assert refused_status(big, size_limits) == 431, 'a trailer over the size budget must be refused'
}

fn test_a_body_over_the_limit_is_refused() {
	limits := limits_with(4, 100, 64 << 10)
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 10\r\n\r\n0123456789',
		limits) == 413
	// A chunked body is checked chunk by chunk, before its bytes are copied.
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n',
		limits) == 413
}

fn test_too_many_headers_is_refused() {
	limits := limits_with(1 << 20, 2, 64 << 10)
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\nY: 2\r\n\r\n', limits) == 431
}

fn test_a_header_block_over_the_limit_is_refused() {
	limits := limits_with(1 << 20, 100, 32)
	assert refused_status('GET / HTTP/1.1\r\nHost: example.com\r\nX-Probe: value-value\r\n\r\n',
		limits) == 431
}

fn test_a_missing_host_header_is_refused_for_http_11() {
	assert refused_status('GET / HTTP/1.1\r\n\r\n', default_limits()) == 400
	mut raw := vix.RawRequest{}
	buf := 'GET / HTTP/1.0\r\n\r\n'.bytes()
	must_head(buf, mut raw, default_limits())
}

fn test_duplicate_and_malformed_host_headers_are_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: user@a\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: a/path\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: a, b\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost:\r\n\r\n', default_limits()) == 400
}

fn test_an_absolute_form_target_is_normalized() {
	buf := 'GET http://example.com/hello?name=vix HTTP/1.1\r\nHost: example.com\r\n\r\n'.bytes()
	mut raw := vix.RawRequest{}
	consumed := must_parse(buf, mut raw, default_limits())
	assert consumed == buf.len
	assert raw.path.bytestr() == '/hello'
	assert raw.query.bytestr() == 'name=vix'
	empty_host := 'GET http://example.com/spec/headers HTTP/1.1\r\nHost:\r\n\r\n'.bytes()
	mut second := vix.RawRequest{}
	must_parse(empty_host, mut second, default_limits())
	assert second.path.bytestr() == '/spec/headers'
}

fn test_control_bytes_in_the_head_are_refused() {
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nX-Nul: a\x00b\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: a\r\nX-Cr: a\rb\r\n\r\n', default_limits()) == 400
	assert refused_status('GET /a\x00b HTTP/1.1\r\nHost: a\r\n\r\n', default_limits()) == 400
	assert refused_status('GET /caf\xc3\xa9 HTTP/1.1\r\nHost: a\r\n\r\n', default_limits()) == 400
	assert refused_status('POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\x00\r\n\r\n', default_limits()) == 400
}

fn test_method_tokens_and_long_hosts_are_validated() {
	assert refused_status('G@T / HTTP/1.1\r\nHost: a\r\n\r\n', default_limits()) == 400
	assert refused_status('GET\x01 / HTTP/1.1\r\nHost: a\r\n\r\n', default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: aaaaaaaaaaaaaaaa"\r\n\r\n',
		default_limits()) == 400
	assert refused_status('GET / HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n', default_limits()) == 0
}

fn test_expect_continue_is_read_from_the_head() {
	buf := 'POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n'.bytes()
	mut raw := vix.RawRequest{}
	head := must_head(buf, mut raw, default_limits())
	assert head.expect_continue
	other := 'GET / HTTP/1.1\r\nHost: a\r\n\r\n'.bytes()
	mut second := vix.RawRequest{}
	assert !must_head(other, mut second, default_limits()).expect_continue
}
