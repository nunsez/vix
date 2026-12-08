module vix

// body_text returns the text of a text body, or `''` for any other variant.
fn body_text(r Response) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn test_response_size() {
	// The budget is a test, not a comment: a field added to Response or to the
	// largest Body variant has to be paid for here. `Stream` carries one function
	// pointer, which fits in the `Body` budget the largest variant sets.
	assert sizeof(Response) == 88
	assert sizeof(Body) == 32
	assert sizeof(Text) == 24
	assert sizeof(File) == 24
	assert sizeof(Stream) == 8
}

fn test_zero_response_is_empty_text() {
	r := Response{}
	assert r.status == 200
	assert r.headers.len == 0
	assert body_text(r) == ''
}

fn test_text_builder() {
	r := text('hi')
	assert r.status == 200
	assert body_text(r) == 'hi'
	assert r.headers.len == 1
	assert r.headers[0].key == 'Content-Type'
	assert r.headers[0].value == 'text/plain; charset=utf-8'
}

fn test_html_builder() {
	r := html('<p>hi</p>')
	assert r.status == 200
	assert body_text(r) == '<p>hi</p>'
	assert r.headers[0].value == 'text/html; charset=utf-8'
}

fn test_json_builder_uses_json2() {
	r := json({
		'ok': true
	}).status(201)
	assert r.status == 201
	assert body_text(r) == '{"ok":true}'
	assert r.headers[0].value == 'application/json; charset=utf-8'
}

fn test_json_builder_encodes_structs() {
	r := json(HeaderKV{
		key:   'a'
		value: 'b'
	})
	assert body_text(r) == '{"key":"a","value":"b"}'
}

fn test_redirect_builder() {
	r := redirect('/login')
	assert r.status == 302
	assert r.headers.len == 1
	assert r.headers[0].key == 'Location'
	assert r.headers[0].value == '/login'
	assert body_text(r) == ''
}

fn test_no_content_builder() {
	r := no_content()
	assert r.status == 204
	assert r.headers.len == 0
	assert body_text(r) == ''
}

fn test_file_builder() {
	r := file('public/index.html')
	assert r.status == 200
	assert r.headers.len == 0
	match r.body {
		File {
			assert r.body.path == 'public/index.html'
		}
		else {
			assert false, 'file: expected a File body'
		}
	}
}

fn test_stream_builder_carries_a_producer() {
	r := stream(fn (mut w StreamWriter) ! {
		w.write('one'.bytes())!
		w.write('two'.bytes())!
	})
	assert r.status == 200
	assert r.headers.len == 0
	assert run_producer(r) == 'one|two'
}

fn test_sse_builder_sets_the_event_headers() {
	r := sse(fn (mut w StreamWriter) ! {
		w.write('data: x\n\n'.bytes())!
	})
	assert r.headers.len == 2
	assert r.headers[0].key == 'Content-Type'
	assert r.headers[0].value == 'text/event-stream'
	assert r.headers[1].key == 'Cache-Control'
	assert r.headers[1].value == 'no-cache'
	assert run_producer(r) == 'data: x\n\n'
}

// Recorder is the `StreamWriter` of this file: it records what a producer writes,
// so a builder is checked without an adapter.
struct Recorder {
mut:
	chunks []string
}

fn (mut r Recorder) write(chunk []u8) ! {
	r.chunks << chunk.bytestr()
}

// run_producer runs the producer of a stream response against a recorder and
// returns the chunks joined by `|`.
fn run_producer(r Response) string {
	produce := match r.body {
		Stream { r.body.produce }
		else {
			assert false, 'expected a Stream body'
			return ''
		}
	}
	if produce == unsafe { nil } {
		assert false, 'expected a producer'
		return ''
	}
	mut recorder := Recorder{}
	mut writer := StreamWriter(&recorder)
	produce(mut writer) or { assert false, 'producer failed: ${err.msg()}' }
	return recorder.chunks.join('|')
}

fn test_header_is_chainable() {
	base := text('x')
	r := base.header_custom('X-A', '1').header_custom('X-B', '2')
	assert r.headers.len == 3
	assert r.headers[1].value == '1'
	assert r.headers[2].value == '2'
	// A chainable method returns a copy: the value it was called on is intact.
	assert base.headers.len == 1
}

fn test_header_enum_writes_canonical_name() {
	r := text('x').header(.www_authenticate, 'Basic')
	assert r.headers[1].key == 'WWW-Authenticate'
	assert r.headers[1].value == 'Basic'
	// The enum form is the string form with the spelling filled in, so a chain
	// can mix both.
	mixed := text('x').header(.etag, 'v1').header_custom('X-Trace', 't')
	assert mixed.headers[1].key == 'ETag'
	assert mixed.headers[2].key == 'X-Trace'
}

fn test_header_chain_does_not_share_storage() {
	base := text('x').header_custom('A', '1').header_custom('B', '2')
	a := base.header_custom('C', '3')
	b := base.header_custom('D', '4')
	assert a.headers.len == 4
	assert a.headers[3].value == '3'
	assert b.headers[3].value == '4'
	assert base.headers.len == 3
}

fn test_status_is_chainable() {
	r := json(1).status(500)
	assert r.status == 500
	assert body_text(r) == '1'
}

fn test_cookie_defaults() {
	r := text('ok').cookie('sid', 'abc')
	assert r.headers.len == 2
	assert r.headers[1].key == 'Set-Cookie'
	assert r.headers[1].value == 'sid=abc; Path=/; SameSite=Lax; HttpOnly'
}

fn test_cookie_all_attributes() {
	r := text('ok').cookie('sid', 'abc',
		path:      '/app'
		domain:    'example.com'
		max_age:   3600
		secure:    true
		http_only: true
		same_site: .lax
	)
	assert r.headers[1].value == 'sid=abc; Path=/app; Domain=example.com; Max-Age=3600; SameSite=Lax; Secure; HttpOnly'
}

fn test_cookie_same_site_values() {
	assert text('').cookie('a', '1', same_site: .strict).headers[1].value == 'a=1; Path=/; SameSite=Strict; HttpOnly'
	assert text('').cookie('a', '1', same_site: .none, secure: true).headers[1].value == 'a=1; Path=/; SameSite=None; Secure; HttpOnly'
	// The default is Lax, written out so no cookie relies on the browser's own default.
	assert text('').cookie('a', '1').headers[1].value == 'a=1; Path=/; SameSite=Lax; HttpOnly'
}

fn test_same_site_header_value() {
	assert SameSite.lax.header_value() == 'Lax'
	assert SameSite.strict.header_value() == 'Strict'
	assert SameSite.none.header_value() == 'None'
}

fn test_cookie_http_only_can_be_disabled() {
	// A cookie the page's own JavaScript has to read, e.g. a CSRF token.
	r := text('').cookie('csrf', 'tok', http_only: false)
	assert r.headers[1].value == 'csrf=tok; Path=/; SameSite=Lax'
}

fn test_cookie_without_path() {
	r := text('').cookie('a', '1', path: '')
	assert r.headers[1].value == 'a=1; SameSite=Lax; HttpOnly'
}

fn test_cookie_negative_max_age_deletes() {
	r := text('').cookie('sid', '', max_age: -1)
	assert r.headers[1].value == 'sid=; Path=/; Max-Age=-1; SameSite=Lax; HttpOnly'
}

fn test_ctx_sugar_matches_builders() {
	c := Ctx{}
	assert c.text('hi') == text('hi')
	assert c.html('<b>') == html('<b>')
	assert c.redirect('/x') == redirect('/x')
	// Response holds a slice, so two responses are compared field by field.
	got := c.json({
		'a': 1
	}).status(201)
	want := json({
		'a': 1
	}).status(201)
	assert got.status == want.status
	assert body_text(got) == body_text(want)
	assert got.headers == want.headers
}
