module vix

import io

// body_text returns the text of a text body, or `''` for any other variant.
fn body_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn test_response_size() {
	// The budget is a test, not a comment: a field added to Response, Reply or to
	// the largest Body variant has to be paid for here. `Stream` carries one
	// function pointer, which fits in the `Body` budget the largest variant sets.
	// The reusable body buffer grew Response from 128 to 176 bytes; `BytesView`
	// carries its borrowed pointer and length inside the 32-byte `Body` budget.
	// A ranged `File` carries its path and two 64-bit bounds, which grows File to
	// 40 bytes, Body to 48 bytes and Response/Reply to 192/80 bytes.
	assert sizeof(Response) == 192
	assert sizeof(Reply) == 80
	assert sizeof(Body) == 48
	assert sizeof(Text) == 24
	assert sizeof(File) == 40
	assert sizeof(Stream) == 8
}

fn test_zero_ctx_is_an_empty_text_response() {
	c := Ctx{}
	r := c.resp.snapshot()
	assert r.status == 200
	assert r.content_type == ''
	assert body_text(r) == ''
}

fn test_text_method() {
	mut c := Ctx{}
	c.resp.text('hi')
	r := c.resp.snapshot()
	assert r.status == 200
	assert body_text(r) == 'hi'
	assert r.content_type == 'text/plain; charset=utf-8'
}

struct CustomText {
	prefix string
}

fn (c CustomText) str() string {
	return '${c.prefix}!'
}

fn test_text_and_html_accept_a_custom_str() {
	mut c := Ctx{}
	c.resp.text(CustomText{ prefix: 'hello' })
	assert body_text(c.resp.snapshot()) == 'hello!'
	assert c.resp.content_type == 'text/plain; charset=utf-8'
	mut c2 := Ctx{}
	c2.resp.html(CustomText{ prefix: '<p>hi</p>' })
	assert body_text(c2.resp.snapshot()) == '<p>hi</p>!'
	assert c2.resp.content_type == 'text/html; charset=utf-8'
}

fn test_html_method() {
	mut c := Ctx{}
	c.resp.html('<p>hi</p>')
	r := c.resp.snapshot()
	assert r.status == 200
	assert body_text(r) == '<p>hi</p>'
	assert r.content_type == 'text/html; charset=utf-8'
}

fn test_json_method_uses_json2() {
	mut c := Ctx{}
	c.resp.status(201)
	c.resp.json({
		'ok': true
	})
	r := c.resp.snapshot()
	assert r.status == 201
	assert body_text(r) == '{"ok":true}'
	assert r.content_type == 'application/json; charset=utf-8'
}

fn test_json_method_encodes_structs() {
	mut c := Ctx{}
	c.resp.json(HeaderKV{
		key:   'a'
		value: 'b'
	})
	assert body_text(c.resp.snapshot()) == '{"key":"a","value":"b"}'
}

fn test_json_writes_into_the_response_buffer_and_reuses_it() {
	mut c := Ctx{}
	c.resp.json({
		'ok': true
	})
	assert c.resp.body is Bytes, 'expected a Bytes body, got ${c.resp.body.type_name()}'
	assert c.resp.body_buf.bytestr() == '{"ok":true}'
	ptr := c.resp.body_buf.data
	c.resp.reset()
	c.resp.json({
		'ok': true
	})
	assert c.resp.body_buf.data == ptr, 'expected reset to keep the body buffer capacity'
	assert body_text(c.resp.snapshot()) == '{"ok":true}'
}

fn test_bytes_method_builds_the_body_in_place() {
	mut c := Ctx{}
	c.resp.bytes(fn (mut out []u8) ! {
		out << 'hello '.bytes()
		out << 'world'.bytes()
	})!
	assert c.resp.body is Bytes
	assert c.resp.body_buf.bytestr() == 'hello world'
	assert c.resp.content_type == ''
	r := c.resp.snapshot()
	assert body_text(r) == 'hello world'
	// The snapshot owns its string: reusing the response buffer must not change it.
	c.resp.reset()
	c.resp.bytes(fn (mut out []u8) ! {
		out << 'other'.bytes()
	})!
	assert body_text(r) == 'hello world'
	assert body_text(c.resp.snapshot()) == 'other'
}

fn test_html_bytes_method_sets_html_content_type() {
	mut c := Ctx{}
	c.resp.html_bytes(fn (mut out []u8) ! {
		out << '<p>hi</p>'.bytes()
	})!
	assert c.resp.body is Bytes
	assert c.resp.content_type == 'text/html; charset=utf-8'
	assert body_text(c.resp.snapshot()) == '<p>hi</p>'
}

fn test_ctx_redirect_sets_status_and_location() {
	mut c := Ctx{}
	c.resp.redirect('/login')!
	r := c.resp.snapshot()
	assert r.status == 302
	assert header_value(c.resp.headers, 'Location') == '/login'
	assert body_text(r) == ''
	mut c2 := Ctx{}
	c2.resp.redirect_with(308, '/docs')!
	assert c2.resp.status == 308
	assert header_value(c2.resp.headers, 'Location') == '/docs'
}

fn test_no_content_method() {
	mut c := Ctx{}
	c.resp.no_content()
	r := c.resp.snapshot()
	assert r.status == 204
	assert r.content_type == ''
	assert body_text(r) == ''
}

fn test_file_method() {
	mut c := Ctx{}
	c.resp.file('public/index.html')
	r := c.resp.snapshot()
	assert r.status == 200
	assert r.content_type == 'text/html; charset=utf-8', r.content_type
	match r.body {
		File {
			assert r.body.path == 'public/index.html'
			assert r.body.range.offset == 0
			assert r.body.range.length == -1
		}
		else {
			assert false, 'file: expected a File body'
		}
	}
	mut c2 := Ctx{}
	c2.resp.file('public/index.html')
	c2.resp.append_header(.content_type, 'application/xml')!
	// `snapshot` carries the builder default; the adapter asks `content_type_or`
	// and writes the explicit header, which is the override.
	assert c2.resp.snapshot().content_type == 'text/html; charset=utf-8'
	assert c2.resp.content_type_or('text/plain') == ''
	assert header_value(c2.resp.headers, 'Content-Type') == 'application/xml'
}

fn test_file_range_method_carries_the_slice() {
	mut c := Ctx{}
	c.resp.file_range('public/data.bin', FileRange{
		offset: 10
		length: 20
	})
	r := c.resp.snapshot()
	assert r.content_type == 'application/octet-stream', r.content_type
	match r.body {
		File {
			assert r.body.path == 'public/data.bin'
			assert r.body.range.offset == 10
			assert r.body.range.length == 20
		}
		else {
			assert false, 'file_range: expected a File body'
		}
	}
}

fn test_stream_method_carries_a_producer() {
	mut c := Ctx{}
	c.resp.stream(fn (mut w io.Writer) ! {
		w.write('one'.bytes())!
		w.write('two'.bytes())!
	})
	r := c.resp.snapshot()
	assert r.status == 200
	assert r.content_type == ''
	assert run_producer(r) == 'one|two'
}

fn test_ctx_sse_sets_the_event_headers() {
	mut c := Ctx{}
	c.resp.sse(fn (mut w io.Writer) ! {
		w.write('data: x\n\n'.bytes())!
	})!
	assert header_value(c.resp.headers, 'Content-Type') == 'text/event-stream'
	assert header_value(c.resp.headers, 'Cache-Control') == 'no-cache'
	assert header_value(c.resp.headers, 'X-Accel-Buffering') == 'no'
	assert run_producer(c.resp.snapshot()) == 'data: x\n\n'
}

fn test_sse_replaces_an_existing_content_type() {
	mut c := Ctx{}
	c.resp.append_header(.content_type, 'application/json')!
	c.resp.sse(fn (mut w io.Writer) ! {})!
	values := c.resp.header_values(.content_type)
	assert values.len == 1, 'expected one Content-Type, got ${values}'
	assert values[0] == 'text/event-stream', 'expected text/event-stream, got "${values[0]}"'
}

// Recorder is the `io.Writer` of this file: it records what a producer writes,
// Recorder is the `io.Writer` of this file: it records what a producer writes,
// so a builder is checked without an adapter.
struct Recorder {
mut:
	chunks []string
}

fn (mut r Recorder) write(chunk []u8) !int {
	r.chunks << chunk.bytestr()
	return chunk.len
}

// run_producer runs the producer of a stream response against a recorder and
// returns the chunks joined by `|`.
fn run_producer(r Reply) string {
	produce := match r.body {
		Stream { r.body.produce }
		else {
			assert false, 'expected a Stream body'
			return ''
		}
	}
	if isnil(produce) {
		assert false, 'expected a producer'
		return ''
	}
	mut recorder := Recorder{}
	mut writer := io.Writer(&recorder)
	produce(mut writer) or { assert false, 'producer failed: ${err.msg()}' }
	return recorder.chunks.join('|')
}

fn test_append_header_keeps_order_and_duplicates() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-A', '1') or {}
	c.resp.append_header_custom('X-B', '2') or {}
	c.resp.append_header(.set_cookie, 'a=1')!
	c.resp.append_header(.set_cookie, 'b=2')!
	assert header_value(c.resp.headers, 'X-A') == '1'
	assert header_value(c.resp.headers, 'X-B') == '2'
	// Repeated names are kept in order, which is what `Set-Cookie` needs.
	assert header_values(c.resp.headers, 'Set-Cookie') == ['a=1', 'b=2']
}

fn test_resp_header_reads_what_the_chain_wrote() {
	mut c := Ctx{}
	assert c.resp.header(.cache_control) == ''
	assert c.resp.header_custom('X-A') == ''
	c.resp.append_header(.cache_control, 'no-store')!
	c.resp.append_header_custom('X-A', '1') or {}
	assert c.resp.header(.cache_control) == 'no-store'
	// The name is matched in any case, as `set_header` and `delete_header` do.
	assert c.resp.header_custom('x-a') == '1'
}

fn test_resp_header_values_returns_every_value_in_order() {
	mut c := Ctx{}
	c.resp.append_header(.set_cookie, 'a=1')!
	c.resp.append_header(.set_cookie, 'b=2')!
	assert c.resp.header_values(.set_cookie) == ['a=1', 'b=2']
	assert c.resp.header_values_custom('set-cookie') == ['a=1', 'b=2']
	assert c.resp.header(.set_cookie) == 'a=1', 'the single-value reader returns the first'
}

fn test_append_header_writes_the_canonical_name() {
	mut c := Ctx{}
	c.resp.append_header(.www_authenticate, 'Basic')!
	assert header_value(c.resp.headers, 'WWW-Authenticate') == 'Basic'
}

fn test_set_header_replaces_and_appends() {
	mut c := Ctx{}
	c.resp.append_header(.cache_control, 'no-store')!
	c.resp.append_header_custom('X-A', '1') or {}
	c.resp.set_header_custom('cache-control', 'max-age=60')!
	assert header_values(c.resp.headers, 'Cache-Control') == ['max-age=60']
	assert header_value(c.resp.headers, 'X-A') == '1'
	c.resp.set_header_custom('X-B', '2')!
	assert header_value(c.resp.headers, 'X-B') == '2'
}

fn test_set_header_collapses_duplicates() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-A', '1') or {}
	c.resp.append_header_custom('X-A', '2')!
	c.resp.set_header_custom('X-A', '3')!
	assert header_values(c.resp.headers, 'X-A') == ['3']
}

fn test_delete_header_keeps_the_rest() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-A', '1') or {}
	c.resp.append_header_custom('X-B', '2') or {}
	c.resp.delete_header_custom('x-a')
	assert header_value(c.resp.headers, 'X-A') == ''
	assert header_value(c.resp.headers, 'X-B') == '2'
	// Removing an absent header is a no-op.
	c.resp.delete_header_custom('X-C')
	assert header_value(c.resp.headers, 'X-B') == '2'
}

fn test_set_and_delete_header_reuse_the_header_buffer() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-A', '1')!
	c.resp.append_header_custom('X-B', '2')!
	c.resp.append_header_custom('X-Pad', 'p'.repeat(64))!
	c.resp.delete_header_custom('X-Pad')
	cap_before := c.resp.headers.cap
	data_before := c.resp.headers.data
	c.resp.set_header_custom('X-A', 'value')!
	assert c.resp.headers.cap == cap_before, 'set_header replaced the reusable buffer'
	assert c.resp.headers.data == data_before, 'set_header allocated a new header buffer'
	c.resp.delete_header_custom('X-B')
	assert c.resp.headers.cap == cap_before, 'delete_header replaced the reusable buffer'
	assert c.resp.headers.data == data_before, 'delete_header allocated a new header buffer'
}

fn test_content_type_header_wins_over_the_builder_default() {
	mut c := Ctx{}
	assert c.resp.content_type_or('text/plain') == 'text/plain'
	c.resp.append_header(.content_type, 'application/xml')!
	assert c.resp.content_type_or('text/plain') == ''
	assert header_value(c.resp.headers, 'Content-Type') == 'application/xml'
	c.resp.delete_header(.content_type)
	assert c.resp.content_type_or('text/plain') == 'text/plain'
}

fn test_header_with_a_line_break_is_rejected() {
	mut c := Ctx{}
	if _ := c.resp.append_header_custom('X-Bad', 'a\r\nInjected: 1') {
		assert false, 'a header with a line break must be rejected'
	} else {
		assert err.msg().contains('line break'), err.msg()
	}
	assert c.resp.headers.len == 0
}

fn test_header_name_must_be_an_http_token() {
	mut c := Ctx{}
	if _ := c.resp.append_header_custom('X Bad', '1') {
		assert false, 'a header name with a space must be rejected'
	} else {
		assert err.msg().contains('not an HTTP token'), err.msg()
	}
	if _ := c.resp.append_header_custom('X:Bad', '1') {
		assert false, 'a header name with a colon must be rejected'
	} else {
		assert err.msg().contains('not an HTTP token'), err.msg()
	}
	assert c.resp.headers.len == 0
}

fn test_header_with_a_line_break_in_the_value_is_rejected_by_enum() {
	mut c := Ctx{}
	if _ := c.resp.append_header(.etag, 'a\r\nInjected: 1') {
		assert false, 'a header with a line break must be rejected'
	} else {
		assert err.msg().contains('line break'), err.msg()
	}
	assert c.resp.headers.len == 0
}

fn test_transport_headers_are_ignored() {
	mut c := Ctx{}
	// Both spellings reach the same check: the enum path and an arbitrary name.
	c.resp.append_header(.content_length, '99')!
	c.resp.append_header(.transfer_encoding, 'chunked')!
	c.resp.append_header(.connection, 'close')!
	c.resp.append_header(.date, 'Mon, 01 Jan 2001 00:00:00 GMT')!
	// A transport header is ignored before the value is validated, because it
	// never reaches the wire.
	c.resp.append_header(.content_length, '99\r\nInjected: 1')!
	c.resp.append_header_custom('content-length', '99')!
	assert c.resp.headers.len == 0
}

fn test_keep_header_commits_what_it_wrote() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-Before', '1') or {}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	assert c.resp.committed == c.resp.headers.len, 'expected the block to be committed'
	assert c.resp.header_custom('X-Request-Id') == 'id-1'
	// A header written after the commit is past it, so an error render drops it.
	c.resp.append_header_custom('X-After', '2') or {}
	assert c.resp.committed < c.resp.headers.len, 'expected the mark to stay behind'
}

fn test_keep_header_by_enum_commits_what_it_wrote() ! {
	mut c := Ctx{}
	c.resp.append_header(.cache_control, 'no-store') or {}
	c.resp.keep_header(.etag, '"v1"') or {}
	assert c.resp.committed == c.resp.headers.len, 'expected the block to be committed'
	assert c.resp.header(.etag) == '"v1"'
	assert c.resp.header(.cache_control) == 'no-store'
}

fn test_commit_marks_every_header_written_so_far() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-A', '1') or {}
	c.resp.append_header_custom('X-B', '2') or {}
	c.resp.commit()
	assert c.resp.committed == c.resp.headers.len, 'expected both headers to be durable'
}

fn test_a_rewrite_moves_the_mark_with_the_lines_it_keeps() {
	mut c := Ctx{}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	c.resp.append_header_custom('X-Drop', 'gone') or {}
	// Deleting a header after the mark leaves the mark on the same lines.
	c.resp.delete_header_custom('X-Drop')
	assert c.resp.committed == c.resp.headers.len, 'expected the id to stay committed'
	// Deleting the committed header itself drops it from the prefix.
	c.resp.delete_header_custom('X-Request-Id')
	assert c.resp.committed == 0, 'expected the mark to follow the deleted line, got ${c.resp.committed}'
	assert c.resp.headers.len == 0
}

fn test_a_rewrite_keeps_the_mark_behind_a_replaced_header() {
	mut c := Ctx{}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	c.resp.append_header_custom('X-After', '2') or {}
	c.resp.set_header_custom('X-After', '3') or {}
	assert c.resp.committed < c.resp.headers.len, 'expected the mark to stay behind the handler header'
	assert c.resp.header_custom('X-After') == '3'
	assert c.resp.header_custom('X-Request-Id') == 'id-1'
}

fn test_reset_clears_the_commit() {
	mut c := Ctx{}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	c.reset()
	assert c.resp.committed == 0, 'expected the mark to be cleared, got ${c.resp.committed}'
	assert c.resp.headers.len == 0
}

fn test_keep_header_with_a_line_break_is_rejected_without_a_commit() {
	mut c := Ctx{}
	if _ := c.resp.keep_header_custom('X-Bad', 'a\r\nInjected: 1') {
		assert false, 'a header with a line break must be rejected'
	} else {
		assert err.msg().contains('line break'), err.msg()
	}
	assert c.resp.committed == 0, 'a rejected header must not be committed'
	assert c.resp.headers.len == 0
}

fn test_status_method_sets_the_code() {
	mut c := Ctx{}
	c.resp.status(500)
	c.resp.json(1)
	r := c.resp.snapshot()
	assert r.status == 500
	assert body_text(r) == '1'
}

fn test_cookie_defaults() {
	mut c := Ctx{}
	c.resp.set_cookie('sid', 'abc')!
	assert header_value(c.resp.headers, 'Set-Cookie') == 'sid=abc; Path=/; SameSite=Lax; HttpOnly'
}

fn test_cookie_all_attributes() {
	mut c := Ctx{}
	c.resp.set_cookie('sid', 'abc',
		path:      '/app'
		domain:    'example.com'
		max_age:   3600
		secure:    true
		http_only: true
		same_site: .lax
	)!
	assert header_value(c.resp.headers, 'Set-Cookie') == 'sid=abc; Path=/app; Domain=example.com; Max-Age=3600; SameSite=Lax; Secure; HttpOnly'
}

fn test_cookie_same_site_values() {
	assert cookie_line(same_site: .strict) == 'a=1; Path=/; SameSite=Strict; HttpOnly'
	assert cookie_line(same_site: .none, secure: true) == 'a=1; Path=/; SameSite=None; Secure; HttpOnly'
	// The default is Lax, written out so no cookie relies on the browser's own default.
	assert cookie_line() == 'a=1; Path=/; SameSite=Lax; HttpOnly'
}

// cookie_line renders one cookie through a context and returns its value.
fn cookie_line(opts CookieOpts) string {
	mut c := Ctx{}
	c.resp.set_cookie('a', '1', opts) or { panic(err.msg()) }
	return header_value(c.resp.headers, 'Set-Cookie')
}

fn test_set_cookie_rejects_an_invalid_name() {
	for name in ['', 'bad name', 'bad;name', 'bad\r\nX-Injected: 1', 'bad/name'] {
		mut c := Ctx{}
		mut rejected := false
		c.resp.set_cookie(name, 'v') or { rejected = true }
		assert rejected, 'cookie name "${name}" must be rejected'
		assert c.resp.headers.len == 0, 'a rejected cookie must not write a header'
	}
}

fn test_set_cookie_rejects_an_invalid_value() {
	for value in ['a b', 'a;b', 'a,b', 'a"b', 'a\\b', 'a\nb', 'a\x00b'] {
		mut c := Ctx{}
		mut rejected := false
		c.resp.set_cookie('sid', value) or { rejected = true }
		assert rejected, 'cookie value "${value}" must be rejected'
		assert c.resp.headers.len == 0, 'a rejected cookie must not write a header'
	}
}

fn test_set_cookie_requires_secure_for_same_site_none() {
	mut c := Ctx{}
	mut rejected := false
	c.resp.set_cookie('sid', 'v', same_site: .none) or { rejected = true }
	assert rejected, 'SameSite=None without Secure must be rejected'
	assert c.resp.headers.len == 0, 'a rejected cookie must not write a header'
}

fn test_set_cookie_accepts_valid_values() {
	mut c := Ctx{}
	c.resp.set_cookie('sid', 'a=b-c_d.e~')!
	assert header_value(c.resp.headers, 'Set-Cookie') == 'sid=a=b-c_d.e~; Path=/; SameSite=Lax; HttpOnly'
}

fn test_same_site_header_value() {
	assert SameSite.lax.header_value() == 'Lax'
	assert SameSite.strict.header_value() == 'Strict'
	assert SameSite.none.header_value() == 'None'
}

fn test_cookie_http_only_can_be_disabled() {
	// A cookie the page's own JavaScript has to read, e.g. a CSRF token.
	assert cookie_line(http_only: false) == 'a=1; Path=/; SameSite=Lax'
}

fn test_cookie_without_path() {
	assert cookie_line(path: '') == 'a=1; SameSite=Lax; HttpOnly'
}

fn test_cookie_negative_max_age_deletes() {
	mut c := Ctx{}
	c.resp.set_cookie('sid', '', max_age: -1)!
	assert header_value(c.resp.headers, 'Set-Cookie') == 'sid=; Path=/; Max-Age=-1; SameSite=Lax; HttpOnly'
}

fn test_delete_cookie_expires_for_the_whole_host() {
	mut c := Ctx{}
	c.resp.delete_cookie('sid')!
	assert header_value(c.resp.headers, 'Set-Cookie') == 'sid=; Path=/; Max-Age=-1; SameSite=Lax; HttpOnly'
}

fn test_delete_cookie_appends_beside_a_set() {
	mut c := Ctx{}
	c.resp.set_cookie('new', 'x')!
	c.resp.delete_cookie('old')!
	assert c.resp.header_values(.set_cookie) == [
		'new=x; Path=/; SameSite=Lax; HttpOnly',
		'old=; Path=/; Max-Age=-1; SameSite=Lax; HttpOnly',
	]
}

fn test_delete_cookie_uses_the_cookie_attributes() {
	mut c := Ctx{}
	c.resp.delete_cookie('sid',
		path:      '/admin'
		domain:    'example.com'
		secure:    true
		same_site: .none
		http_only: false
		max_age:   60
	)!
	assert c.resp.header_values(.set_cookie) == [
		'sid=; Path=/admin; Domain=example.com; Max-Age=-1; SameSite=None; Secure',
	]
}

fn test_header_rewrites_handle_a_block_without_crlf() {
	mut c := Ctx{}
	c.resp.headers = 'X-A: 1\r\nX-B: 2'.bytes()
	c.resp.delete_header_custom('X-B')
	assert c.resp.headers == 'X-A: 1\r\n'.bytes()
	c.resp.headers = 'X-A: 1\r\nX-B: 2'.bytes()
	c.resp.set_header_custom('X-B', '3')!
	assert c.resp.headers == 'X-A: 1\r\nX-B: 3\r\n'.bytes()
	c.resp.headers = 'X-A: 1'.bytes()
	c.resp.delete_header_custom('X-A')
	assert c.resp.headers.len == 0
}

fn test_bytes_view_borrows_the_body_and_resets() {
	data := 'borrowed'.bytes()
	mut c := Ctx{}
	c.resp.bytes_view(data)
	match c.resp.body {
		BytesView {
			assert c.resp.body.bytes() == data
		}
		else {
			assert false
		}
	}
	c.resp.reset()
	assert c.resp.body is Text
}

fn test_close_connection_parses_the_connection_token() {
	mut c := Ctx{}
	c.resp.headers << 'Connection: keep-alive\r\n'.bytes()
	assert !c.resp.closes_connection()
	c.resp.close_connection()
	assert c.resp.closes_connection()
	assert c.resp.header_values(.connection) == ['keep-alive', 'close']
	mut d := Ctx{}
	d.resp.headers << 'Connection: Upgrade, close\r\n'.bytes()
	assert d.resp.closes_connection()
	d.resp.close_connection()
	assert d.resp.header_values(.connection) == ['Upgrade, close']
}
