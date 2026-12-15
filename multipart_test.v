module vix

import io
import os

// mp_boundary is the delimiter every fixture uses. The bodies below are
// written as text so a test reads the wire format directly.
const mp_boundary = 'vixBoundary'

// multipart_body is a two-part form: a text field and a small upload.
fn multipart_body() []u8 {
	return ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="title"\r\n' +
		'\r\n' +
		'hello\r\n' +
		'--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="file"; filename="a.txt"\r\n' +
		'Content-Type: text/plain\r\n' +
		'\r\n' +
		'file bytes\r\n' +
		'--${mp_boundary}--\r\n').bytes()
}

// multipart_content_type is the header value the fixtures send.
fn multipart_content_type() string {
	return 'multipart/form-data; boundary=${mp_boundary}'
}

// multipart_request builds the adapter-side request of a form body.
fn multipart_request(source BodySource) &RawRequest {
	return multipart_request_with(multipart_content_type(), source)
}

// multipart_request_with builds a request whose `Content-Type` is `content_type`,
// so a test can send a header the parser must refuse.
fn multipart_request_with(content_type string, source BodySource) &RawRequest {
	headers := if content_type == '' {
		[]u8{}
	} else {
		'Content-Type: ${content_type}\r\n'.bytes()
	}
	return &RawRequest{
		method:  'POST'.bytes()
		path:    '/upload'.bytes()
		headers: headers
		source:  source
	}
}

// multipart_ctx wraps a body source in a request with no application, so the
// default limits apply.
fn multipart_ctx(source BodySource) Ctx {
	return Ctx{
		req: Request{
			raw: multipart_request(source)
		}
	}
}

// multipart_status_of runs `form` and returns the status of the `HttpError` it
// failed with, or 0 when it did not fail.
fn multipart_status_of(form fn () !) int {
	mut status := 0
	form() or {
		if err is HttpError {
			status = err.status
		}
	}
	return status
}

// MultipartState is the app struct of the handler tests.
@[heap]
struct MultipartState {}

// multipart_app builds an application with one upload route and `max` as the
// body limit.
fn multipart_app(max i64, handler Handler) !&App {
	app := new(&MultipartState{})
	app.configure(
		limits: Limits{
			max_body_size: max
		}
	)
	app.routes(fn [handler] (mut r Router) ! {
		r.post('/upload', handler)!
	})!
	return app
}

// multipart_body_with_file is a two-part form whose upload is `payload`, large
// enough to cross a small spill threshold.
fn multipart_body_with_file(payload string) []u8 {
	return ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="title"\r\n' +
		'\r\n' +
		'hello\r\n' +
		'--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="file"; filename="a.txt"\r\n' +
		'Content-Type: text/plain\r\n' +
		'\r\n' +
		payload + '\r\n' +
		'--${mp_boundary}--\r\n').bytes()
}

// multipart_reply_text is the text of a `Text` reply.
fn multipart_reply_text(reply Reply) string {
	match reply.body {
		Text { return reply.body.value }
		else { return '' }
	}
}

// MultipartChunkReader delivers a body in pieces of `size` bytes, so a form is
// parsed across a chunk boundary the test chooses.
struct MultipartChunkReader {
mut:
	data []u8
	pos  int
	size int
}

fn (mut r MultipartChunkReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	end := if r.pos + r.size < r.data.len { r.pos + r.size } else { r.data.len }
	n := copy(mut buf, r.data[r.pos..end])
	r.pos += n
	return n
}

fn test_multipart_parses_a_buffered_body() {
	mut c := multipart_ctx(Buffered{
		data: multipart_body()
	})
	form := c.req.multipart()!
	assert form.parts.len == 2
	assert form.parts[0].name == 'title'
	assert form.parts[0].file_name == ''
	assert form.parts[0].content_type == ''
	assert form.parts[0].data == 'hello'.bytes()
	assert form.parts[0].size == 'hello'.len
	assert form.parts[0].path == ''
	assert form.parts[1].name == 'file'
	assert form.parts[1].file_name == 'a.txt'
	assert form.parts[1].content_type == 'text/plain'
	assert form.parts[1].data == 'file bytes'.bytes()
	assert form.parts[1].size == 'file bytes'.len
	assert form.parts[1].path == ''
}

fn test_multipart_looks_up_a_field_and_a_file_by_name() {
	mut c := multipart_ctx(Buffered{
		data: multipart_body()
	})
	form := c.req.multipart()!
	assert form.field('title') or { 'absent' } == 'hello'
	if _ := form.field('file') {
		assert false, 'a file part is not a field'
	}
	if _ := form.file('title') {
		assert false, 'a plain field is not a file'
	}
	part := form.file('file') or { panic('the file part is missing') }
	assert part.file_name == 'a.txt'
	assert part.data == 'file bytes'.bytes()
	if _ := form.field('missing') {
		assert false, 'an absent field returned a value'
	}
	if _ := form.file('missing') {
		assert false, 'an absent file returned a value'
	}
}

fn test_multipart_field_returns_the_first_part_and_an_empty_value() {
	body := ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="dup"\r\n\r\nfirst\r\n' +
		'--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="empty"\r\n\r\n\r\n' +
		'--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="dup"\r\n\r\nsecond\r\n' +
		'--${mp_boundary}--\r\n').bytes()
	mut c := multipart_ctx(Buffered{
		data: body
	})
	form := c.req.multipart()!
	assert form.field('dup') or { '' } == 'first'
	assert form.field('empty') or { 'absent' } == ''
}

fn test_multipart_views_a_buffered_body_in_place() {
	mut body := multipart_body()
	mut c := multipart_ctx(Buffered{
		data: body
	})
	form := c.req.multipart()!
	at := body.bytestr().index('file bytes') or { -1 }
	assert at >= 0
	body[at] = `F`
	assert form.parts[1].data.bytestr() == 'File bytes', 'the part is a view, not a copy'
}

fn test_multipart_parses_a_stream_split_at_every_offset() {
	payload := multipart_body()
	for size in 1 .. payload.len + 1 {
		mut reader := MultipartChunkReader{
			data: payload
			size: size
		}
		mut c := multipart_ctx(Streaming{
			reader: &reader
			length: payload.len
		})
		form := c.req.multipart()!
		assert form.parts.len == 2, 'chunk ${size}'
		assert form.parts[0].name == 'title', 'chunk ${size}'
		assert form.parts[0].data == 'hello'.bytes(), 'chunk ${size}'
		assert form.parts[1].name == 'file', 'chunk ${size}'
		assert form.parts[1].file_name == 'a.txt', 'chunk ${size}'
		assert form.parts[1].content_type == 'text/plain', 'chunk ${size}'
		assert form.parts[1].data == 'file bytes'.bytes(), 'chunk ${size}'
	}
}

fn test_multipart_accepts_a_quoted_boundary_and_extra_parameters() {
	mut c := Ctx{
		req: Request{
			raw: multipart_request_with('Multipart/Form-Data; charset=utf-8; boundary="${mp_boundary}"',
				Buffered{
					data: multipart_body()
				})
		}
	}
	form := c.req.multipart()!
	assert form.parts.len == 2
}

fn test_multipart_ignores_a_preamble_and_an_epilogue() {
	body := ('preamble text\r\n' +
		'--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="field"\r\n' +
		'\r\n' +
		'value\r\n' +
		'--${mp_boundary}--\r\n' +
		'epilogue text\r\n').bytes()
	mut c := multipart_ctx(Buffered{
		data: body
	})
	form := c.req.multipart()!
	assert form.parts.len == 1
	assert form.parts[0].data == 'value'.bytes()
}

fn test_multipart_parses_an_empty_part_and_binary_bytes() {
	body := ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="empty"\r\n' +
		'\r\n' +
		'\r\n' +
		'--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="blob"\r\n' +
		'\r\n' +
		'line1\r\n--nottheboundary\r\nline2\x00\r\n' +
		'--${mp_boundary}--\r\n').bytes()
	mut c := multipart_ctx(Buffered{
		data: body
	})
	form := c.req.multipart()!
	assert form.parts.len == 2
	assert form.parts[0].data.len == 0
	assert form.parts[1].data == 'line1\r\n--nottheboundary\r\nline2\x00'.bytes()
}

fn test_multipart_unescapes_a_quoted_file_name() {
	body := ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="file"; filename="a\\"b.txt"\r\n' +
		'\r\n' +
		'x\r\n' +
		'--${mp_boundary}--\r\n').bytes()
	mut c := multipart_ctx(Buffered{
		data: body
	})
	form := c.req.multipart()!
	assert form.parts[0].file_name == 'a"b.txt'
}

// MultipartBadType is a `Content-Type` the parser must refuse.
struct MultipartBadType {
	input string
}

@[assert_continues]
fn test_multipart_requires_a_form_content_type() {
	cases := [
		MultipartBadType{''},
		MultipartBadType{'application/json'},
		MultipartBadType{'multipart/form-data'},
		MultipartBadType{'multipart/form-data; boundary='},
		MultipartBadType{'multipart/form-data; boundary=a\x01b'},
	]
	for case in cases {
		mut c := Ctx{
			req: Request{
				raw: multipart_request_with(case.input, Buffered{
					data: multipart_body()
				})
			}
		}
		assert multipart_status_of(fn [mut c] () ! {
			c.req.multipart()!
		}) == 400, 'accepted Content-Type "${case.input}"'
	}
}

// MultipartBadBody is a body the parser must refuse.
struct MultipartBadBody {
	input string
}

@[assert_continues]
fn test_multipart_rejects_a_malformed_body() {
	cases := [
		MultipartBadBody{'--${mp_boundary}\r\nContent-Disposition: form-data; name="a"\r\n\r\nx\r\n'},
		MultipartBadBody{'--${mp_boundary}\r\nContent-Disposition: form-data; name="a"'},
		MultipartBadBody{'--${mp_boundary}\r\nContent-Type: text/plain\r\n\r\nx\r\n--${mp_boundary}--\r\n'},
		MultipartBadBody{'--${mp_boundary}\r\nContent-Disposition: form-data; name="a\r\n\r\nx\r\n--${mp_boundary}--\r\n'},
		MultipartBadBody{'--\r\n\r\n'},
		MultipartBadBody{'--${mp_boundary}X\r\n\r\n'},
	]
	for case in cases {
		mut c := multipart_ctx(Buffered{
			data: case.input.bytes()
		})
		assert multipart_status_of(fn [mut c] () ! {
			c.req.multipart()!
		}) == 400, 'accepted malformed body "${case.input}"'
	}
}

fn test_multipart_reads_the_body_once() {
	mut c := multipart_ctx(Buffered{
		data: multipart_body()
	})
	_ := c.req.multipart()!
	assert multipart_status_of(fn [mut c] () ! {
		c.req.multipart()!
	}) == 500
}

fn test_multipart_over_the_limit_is_a_413() {
	app := multipart_app(8, fn (mut c Ctx) ! {
		form := c.req.multipart()!
		c.resp.text('${form.parts.len}')
	})!
	resp := app.serve(multipart_request(Buffered{
		data: multipart_body()
	}))
	assert resp.status == 413, 'expected 413, got ${resp.status}'
}

fn test_multipart_streamed_over_the_limit_is_a_413() {
	app := multipart_app(8, fn (mut c Ctx) ! {
		form := c.req.multipart()!
		c.resp.text('${form.parts.len}')
	})!
	mut reader := MultipartChunkReader{
		data: multipart_body()
		size: 3
	}
	resp := app.serve(multipart_request(Streaming{
		reader: &reader
		length: -1
	}))
	assert resp.status == 413, 'expected 413, got ${resp.status}'
}

fn test_multipart_serves_through_a_handler() {
	app := multipart_app(1 << 20, fn (mut c Ctx) ! {
		form := c.req.multipart()!
		c.resp.text(form.parts[1].data.bytestr())
	})!
	resp := app.serve(multipart_request(Buffered{
		data: multipart_body()
	}))
	assert resp.status == 200
	assert multipart_reply_text(resp) == 'file bytes'
}

fn test_part_save_writes_a_file() {
	dir := os.join_path(os.temp_dir(), 'vix_multipart_save_${os.getpid()}')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	part := Part{
		name:      'file'
		file_name: 'a.txt'
		data:      'payload'.bytes()
	}
	path := part.save(dir)!
	assert path == os.join_path_single(dir, 'a.txt')
	assert os.read_file(path)! == 'payload'
}

fn test_part_save_refuses_a_name_that_escapes() {
	dir := os.join_path(os.temp_dir(), 'vix_multipart_refuse_${os.getpid()}')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	for name in ['../escape.txt', '..', '.', 'a/b.txt', 'a\\b.txt', 'a:b', ''] {
		part := Part{
			name:      'file'
			file_name: name
			data:      'x'.bytes()
		}
		part.save(dir) or {
			assert err is HttpError
			assert err.status == 400
			continue
		}
		assert false, 'accepted file name "${name}"'
	}
}

fn test_part_save_refuses_a_field_without_a_file_name() {
	part := Part{
		name: 'title'
		data: 'x'.bytes()
	}
	part.save(os.temp_dir()) or {
		assert err is HttpError
		assert err.status == 400
		return
	}
	assert false, 'saved a part that is not a file'
}

// MultipartSpillState records what a handler saw of a form whose file part may
// have spilled to disk.
@[heap]
struct MultipartSpillState {
mut:
	path  string
	data  int
	size  int
	bytes string
	field string
	saved string
}

// observe records the form the handler saw. It is a method because a closure
// captures the pointer immutably and a field write is not allowed there.
fn (mut s MultipartSpillState) observe(form &Multipart, save_dir string) ! {
	s.field = form.field('title') or { '' }
	if part := form.file('file') {
		s.path = part.path
		s.data = part.data.len
		s.size = part.size
		s.bytes = (part.bytes()!).bytestr()
		if save_dir != '' {
			s.saved = part.save(save_dir)!
		}
	}
}

// multipart_spill_dir is a per-test temp directory, so a test never reads a file
// another one wrote.
fn multipart_spill_dir(tag string) string {
	return os.join_path(os.temp_dir(), 'vix_multipart_${tag}_${os.getpid()}')
}

// multipart_spill_app builds an application whose form spills a file part past
// `threshold` bytes. The handler records the part and saves it when `save_dir` is
// set.
fn multipart_spill_app(state &MultipartSpillState, threshold i64, temp_dir string, save_dir string) !&App {
	app := new(state)
	app.configure(
		limits:    Limits{
			max_body_size: 1 << 20
		}
		multipart: MultipartOpts{
			memory_threshold: threshold
			temp_dir:         temp_dir
		}
	)
	app.routes(fn [state, save_dir] (mut r Router) ! {
		r.post('/upload', fn [state, save_dir] (mut c Ctx) ! {
			form := c.req.multipart()!
			state.observe(&form, save_dir)!
			c.resp.text('ok')
		})!
	})!
	return app
}

fn test_a_streamed_file_part_spills_to_a_temp_file() {
	dir := multipart_spill_dir('spill')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	payload := 'A'.repeat(256)
	state := &MultipartSpillState{}
	app := multipart_spill_app(state, 8, dir, '')!
	mut reader := MultipartChunkReader{
		data: multipart_body_with_file(payload)
		size: 3
	}
	raw := multipart_request(Streaming{
		reader: &reader
		length: -1
	})
	resp := app.serve(raw)
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert state.path.starts_with(dir), state.path
	assert state.data == 0, 'a spilled part keeps no bytes in memory'
	assert state.size == payload.len, 'expected ${payload.len}, got ${state.size}'
	assert state.bytes == payload, state.bytes
	assert state.field == 'hello', 'a plain field stays in memory'
	assert raw.body_drained(), 'the parser reads the body to its end'
	assert !os.exists(state.path), 'the temp file is removed with the request'
}

fn test_a_streamed_file_part_under_the_threshold_stays_in_memory() {
	state := &MultipartSpillState{}
	app := multipart_spill_app(state, 1 << 10, os.temp_dir(), '')!
	mut reader := MultipartChunkReader{
		data: multipart_body()
		size: 4
	}
	resp := app.serve(multipart_request(Streaming{
		reader: &reader
		length: -1
	}))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert state.path == '', 'a part under the threshold must stay in memory'
	assert state.data == 'file bytes'.len, 'expected ${'file bytes'.len}, got ${state.data}'
	assert state.bytes == 'file bytes', state.bytes
}

fn test_a_streamed_field_is_never_spilled() {
	dir := multipart_spill_dir('field')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	state := &MultipartSpillState{}
	app := multipart_spill_app(state, 4, dir, '')!
	body := ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="title"\r\n\r\n' +
		'x'.repeat(64) + '\r\n' +
		'--${mp_boundary}--\r\n').bytes()
	mut reader := MultipartChunkReader{
		data: body
		size: 5
	}
	resp := app.serve(multipart_request(Streaming{
		reader: &reader
		length: -1
	}))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert state.field.len == 64, 'a field over the threshold is still a field'
	assert state.path == '', 'a field is not an upload and never spills'
}

fn test_save_copies_a_spilled_part() {
	dir := multipart_spill_dir('save')
	saved_dir := os.join_path(dir, 'saved')
	os.mkdir_all(saved_dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	payload := 'A'.repeat(256)
	state := &MultipartSpillState{}
	app := multipart_spill_app(state, 8, dir, saved_dir)!
	mut reader := MultipartChunkReader{
		data: multipart_body_with_file(payload)
		size: 4
	}
	resp := app.serve(multipart_request(Streaming{
		reader: &reader
		length: -1
	}))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert state.saved == os.join_path_single(saved_dir, 'a.txt'), state.saved
	assert os.read_file(state.saved)! == payload
	assert !os.exists(state.path), 'the temp file is removed after the copy'
}

fn test_multipart_rejects_a_malformed_streamed_body() {
	for body in [
		'--${mp_boundary}\r\nContent-Disposition: form-data; name="a"\r\n\r\nx\r\n',
		'--${mp_boundary}\r\nContent-Disposition: form-data; name="a"',
		'--${mp_boundary}\r\nContent-Disposition: form-data; name="a"\r\n\r\nx',
	] {
		mut reader := MultipartChunkReader{
			data: body.bytes()
			size: 2
		}
		mut c := multipart_ctx(Streaming{
			reader: &reader
			length: -1
		})
		assert multipart_status_of(fn [mut c] () ! {
			c.req.multipart()!
		}) == 400, 'accepted malformed streamed body "${body}"'
	}
}

fn test_multipart_opts_resolved_fills_the_defaults() {
	defaults := MultipartOpts{}.resolved()
	assert defaults.memory_threshold == default_multipart_threshold
	assert defaults.temp_dir == os.temp_dir()
	custom := MultipartOpts{
		memory_threshold: 4
		temp_dir:         '/tmp/vix-test'
	}.resolved()
	assert custom.memory_threshold == 4
	assert custom.temp_dir == '/tmp/vix-test'
}

fn test_a_temp_file_write_failure_closes_the_descriptor() {
	dir := multipart_spill_dir('write-fail')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'readonly')
	os.write_file(path, '')!
	mut buf := 'x'.bytes()
	mut spill := PartBody{
		file:     os.open(path)!
		path:     path
		spilled:  true
		temp_dir: dir
		raw:      &RawRequest{}
	}
	mut spill_failed := false
	spill.spill(buf, 0, 1) or { spill_failed = true }
	assert spill_failed, 'expected writing a read-only file to fail'
	assert !spill.file.is_opened, 'a failed spill must close the temp file'
	mut finish := PartBody{
		file:     os.open(path)!
		path:     path
		spilled:  true
		temp_dir: dir
		raw:      &RawRequest{}
	}
	mut finish_failed := false
	finish.finish(Part{
		name:      'file'
		file_name: 'a.txt'
	}, buf, 0, 1, false) or { finish_failed = true }
	assert finish_failed, 'expected finishing a read-only file to fail'
	assert !finish.file.is_opened, 'a failed finish must close the temp file'
}

fn test_a_malformed_streamed_form_leaves_no_temp_file() {
	dir := multipart_spill_dir('leak')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	state := &MultipartSpillState{}
	app := multipart_spill_app(state, 8, dir, '')!
	// The file part crosses the threshold and the body then ends without a closing
	// delimiter, so the parse fails after the temp file already exists.
	body := ('--${mp_boundary}\r\n' +
		'Content-Disposition: form-data; name="file"; filename="a.txt"\r\n\r\n' +
		'A'.repeat(256)).bytes()
	mut reader := MultipartChunkReader{
		data: body
		size: 3
	}
	resp := app.serve(multipart_request(Streaming{
		reader: &reader
		length: -1
	}))
	assert resp.status == 400, 'expected 400, got ${resp.status}'
	files := os.ls(dir)!
	assert files.len == 0, 'the temp file leaked: ${files}'
}
