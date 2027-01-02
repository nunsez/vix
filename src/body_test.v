module vix

import io

// ChunkReader delivers a body in fixed-size pieces, so a test checks that a
// handler sees the same bytes whatever chunk boundaries the transport chooses.
struct ChunkReader {
mut:
	data []u8
	pos  int
	size int
}

fn (mut r ChunkReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	end := if r.pos + r.size < r.data.len { r.pos + r.size } else { r.data.len }
	n := copy(mut buf, r.data[r.pos..end])
	r.pos += n
	return n
}

// body_fixture builds a context whose request carries `source` and no
// application, so the default limits apply. It is local instead of reusing the
// `fixture` of `ctx_test.v` because every test file here compiles on its own.
fn body_fixture(source BodySource) Ctx {
	raw := &RawRequest{
		path:   '/body'.bytes()
		source: source
	}
	return Ctx{
		req: Request{
			raw: raw
		}
	}
}

// BodyState is the app struct of this file: the handlers only read the request.
@[heap]
struct BodyState {}

// body_app returns an application with one POST route and `max` as the body limit.
fn body_app(max i64, handler Handler) !&App {
	app := new(&BodyState{})
	app.configure(
		limits: Limits{
			max_body_size: max
		}
	)
	app.routes(fn [handler] (mut r Router) ! {
		r.post('/body', handler)!
	})!
	return app
}

// body_streaming_request builds the adapter-side request of a streamed body that
// announces `length`.
fn body_streaming_request(mut reader io.Reader, length i64) &RawRequest {
	return &RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Streaming{
			reader: reader
			length: length
		}
	}
}

// body_status_of runs `read` and returns the status of the `HttpError` it failed
// with, or 0 when it did not fail.
fn body_status_of(read fn () !) int {
	mut status := 0
	read() or {
		if err is HttpError {
			status = err.status
		}
	}
	return status
}

fn test_body_str_caches_the_buffered_body() {
	mut raw := &RawRequest{
		path:   '/x'.bytes()
		source: Buffered{
			data: 'hello'.bytes()
		}
	}
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	assert c.req.body_str()! == 'hello'
	raw.source = Buffered{
		data: 'jello'.bytes()
	}
	assert c.req.body_str()! == 'hello', 'the first read is the cached one'
	assert c.req.cached_body == 'hello'
}

fn test_body_reader_reads_a_buffered_body() {
	mut c := body_fixture(Buffered{
		data: 'hello'.bytes()
	})
	mut reader := c.req.body_reader() or { panic(err) }
	assert body_read_all(mut reader) == 'hello'
}

fn test_body_reader_reads_a_stream_across_chunk_boundaries() {
	mut c := body_fixture(Streaming{
		reader: &ChunkReader{
			data: 'hello world'.bytes()
			size: 3
		}
		length: -1
	})
	mut reader := c.req.body_reader() or { panic(err) }
	assert body_read_all(mut reader) == 'hello world'
}

fn test_body_str_reads_a_stream() {
	mut c := body_fixture(Streaming{
		reader: &ChunkReader{
			data: 'hello world'.bytes()
			size: 4
		}
		length: 11
	})
	assert c.req.body_str()! == 'hello world'
}

fn test_body_i64_parses_both_sources() {
	mut buffered := body_fixture(Buffered{
		data: '  -42\r\n'.bytes()
	})
	assert buffered.req.body_i64()! == -42
	mut max_buffered := body_fixture(Buffered{
		data: '+9223372036854775807'.bytes()
	})
	assert max_buffered.req.body_i64()! == i64(9223372036854775807)
	mut min_buffered := body_fixture(Buffered{
		data: '-9223372036854775808'.bytes()
	})
	assert min_buffered.req.body_i64()! == i64(-9223372036854775807) - 1

	mut streamed := body_fixture(Streaming{
		reader: &ChunkReader{
			data: '  -42\r\n'.bytes()
			size: 1
		}
		length: -1
	})
	assert streamed.req.body_i64()! == -42
	mut max_streamed := body_fixture(Streaming{
		reader: &ChunkReader{
			data: '9223372036854775807'.bytes()
			size: 3
		}
		length: 19
	})
	assert max_streamed.req.body_i64()! == i64(9223372036854775807)
	mut min_streamed := body_fixture(Streaming{
		reader: &ChunkReader{
			data: '-9223372036854775808'.bytes()
			size: 4
		}
		length: 20
	})
	assert min_streamed.req.body_i64()! == i64(-9223372036854775807) - 1
}

fn test_body_i64_rejects_malformed_values() {
	for text in ['', '   ', '+', '-', '12abc', '1_0', '9223372036854775808', '-9223372036854775809',
		'--1', '1 2'] {
		mut buffered := body_fixture(Buffered{
			data: text.bytes()
		})
		mut failed := false
		buffered.req.body_i64() or {
			failed = true
			assert err is HttpError
			assert err.status == 400
			assert err.code == 'invalid_body'
		}
		assert failed, '${text}: buffered body_i64 must be rejected'

		mut streamed := body_fixture(Streaming{
			reader: &ChunkReader{
				data: text.bytes()
				size: 1
			}
			length: -1
		})
		failed = false
		streamed.req.body_i64() or {
			failed = true
			assert err is HttpError
			assert err.status == 400
			assert err.code == 'invalid_body'
		}
		assert failed, '${text}: streamed body_i64 must be rejected'
	}
}

fn test_body_i64_consumes_and_honours_the_limit() {
	mut buffered := body_fixture(Buffered{
		data: '7'.bytes()
	})
	assert buffered.req.body_i64()! == 7
	assert body_status_of(fn [mut buffered] () ! {
		buffered.req.body_str()!
	}) == 500

	mut streamed := body_fixture(Streaming{
		reader: &ChunkReader{
			data: '7'.bytes()
			size: 1
		}
		length: 1
	})
	assert streamed.req.body_i64()! == 7
	assert body_status_of(fn [mut streamed] () ! {
		streamed.req.body_i64()!
	}) == 500

	app := body_app(2, fn (mut c Ctx) ! {
		n := c.req.body_i64()!
		c.resp.text('${n}')
	})!
	resp := app.serve(&RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: '123'.bytes()
		}
	})
	assert resp.status == 413, 'expected 413, got ${resp.status}'
}

fn test_body_str_reads_a_stream_of_unknown_length() {
	mut c := body_fixture(Streaming{
		reader: &ChunkReader{
			data: 'hello world'.bytes()
			size: 5
		}
		length: -1
	})
	assert c.req.body_str()! == 'hello world'
}

fn test_a_streamed_body_is_a_c_string() {
	// A V string is a C string: the byte after the body must be zero, or a C
	// consumer of `body_str` reads past the end of it.
	mut declared := body_fixture(Streaming{
		reader: &ChunkReader{
			data: 'hello world'.bytes()
			size: 4
		}
		length: 11
	})
	body := declared.req.body_str()!
	assert body == 'hello world'
	assert unsafe { body.str[body.len] } == 0

	// The same when the body fills its buffer exactly: the terminator needs a byte
	// the buffer did not have, so the buffer grows for it.
	mut chunked := body_fixture(Streaming{
		reader: &ChunkReader{
			data: 'x'.repeat(body_chunk).bytes()
			size: 4096
		}
		length: -1
	})
	full := chunked.req.body_str()!
	assert full.len == body_chunk
	assert unsafe { full.str[full.len] } == 0
}

fn test_a_streamed_body_that_declares_no_length_is_empty() {
	mut c := body_fixture(Streaming{
		reader: &ChunkReader{
			data: []u8{}
			size: 4
		}
		length: 0
	})
	assert c.req.body_str()! == ''

	// A declared zero is not a promise: a reader that sends bytes anyway is read to
	// its end, the same way a body longer than its `Content-Length` is.
	mut lying := body_fixture(Streaming{
		reader: &ChunkReader{
			data: 'still here'.bytes()
			size: 4
		}
		length: 0
	})
	assert lying.req.body_str()! == 'still here'
}

fn test_the_body_is_read_once() {
	mut c := body_fixture(Buffered{
		data: 'hello'.bytes()
	})
	_ := c.req.body_reader() or { panic(err) }
	assert body_status_of(fn [mut c] () ! {
		c.req.body_str()!
	}) == 500, 'a second read of the body is a handler bug'
}

fn test_body_str_consumes_the_one_body_source() {
	mut c := body_fixture(Buffered{
		data: 'hello'.bytes()
	})
	assert c.req.body_str()! == 'hello'
	assert body_status_of(fn [mut c] () ! {
		c.req.body_reader()!
	}) == 500, 'body_str() and body_reader() share the one source'
}

fn test_body_length_is_the_buffer_or_the_declared_length() {
	buffered := &RawRequest{
		source: Buffered{
			data: 'hello'.bytes()
		}
	}
	assert buffered.body_length() == 5
	mut chunk := ChunkReader{
		data: 'hello'.bytes()
		size: 2
	}
	streamed := body_streaming_request(mut chunk, 5)
	assert streamed.body_length() == 5
	unknown := body_streaming_request(mut chunk, -1)
	assert unknown.body_length() == -1
}

fn test_a_buffered_body_is_always_drained() {
	// The whole body is in the adapter's hands, so the connection has nothing left
	// of it whatever the handler read.
	raw := &RawRequest{
		source: Buffered{
			data: 'hello'.bytes()
		}
	}
	assert raw.body_drained()
}

fn test_a_stream_is_drained_only_after_it_reaches_its_end() {
	mut chunk := ChunkReader{
		data: 'hello world'.bytes()
		size: 3
	}
	mut raw := body_streaming_request(mut chunk, 11)
	assert !raw.body_drained(), 'nothing was read yet'
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	mut reader := c.req.body_reader() or { panic(err) }
	mut buf := []u8{len: 4}
	_ := reader.read(mut buf) or { panic(err) }
	assert !raw.body_drained(), 'a partial read leaves the rest on the wire'
	assert body_read_all(mut reader) == 'lo world'
	assert raw.body_drained(), 'reading to the end drains the stream'
}

fn test_discard_body_reads_what_the_handler_left() {
	mut chunk := ChunkReader{
		data: 'hello world'.bytes()
		size: 4
	}
	mut raw := body_streaming_request(mut chunk, 11)
	assert !raw.body_drained()
	raw.discard_body(Limits{})!
	assert raw.body_drained()
	assert chunk.pos == chunk.data.len, 'the adapter drained every byte'
}

fn test_discard_body_of_a_buffered_body_is_a_noop() {
	mut raw := &RawRequest{
		source: Buffered{
			data: 'hello'.bytes()
		}
	}
	assert raw.body_drained()
	raw.discard_body(Limits{})!
	assert raw.body_drained()
}

fn test_discard_body_stops_at_the_limit() {
	mut chunk := ChunkReader{
		data: '0123456789'.bytes()
		size: 3
	}
	mut raw := body_streaming_request(mut chunk, -1)
	limits := Limits{
		max_body_size: 4
	}
	assert body_status_of(fn [raw, limits] () ! {
		raw.discard_body(limits)!
	}) == 413, 'an over-limit drain is the same 413 the handler would see'
	assert !raw.body_drained(), 'a body over the limit leaves the connection unusable'
}

fn test_the_body_limit_is_shared_between_the_handler_and_the_drain() {
	// A handler that reads a part of the body must not reset the budget: the
	// limit belongs to the body, so the adapter's drain continues the count.
	mut chunk := ChunkReader{
		data: '0123456789'.bytes()
		size: 3
	}
	mut raw := body_streaming_request(mut chunk, -1)
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	mut reader := c.req.body_reader() or { panic(err) }
	mut buf := []u8{len: 3}
	_ := reader.read(mut buf) or { panic(err) }
	assert raw.body_read == 3
	limits := Limits{
		max_body_size: 4
	}
	assert body_status_of(fn [raw, limits] () ! {
		raw.discard_body(limits)!
	}) == 413, 'the drain continues the handler count, not a fresh budget'
	assert !raw.body_drained()
}

fn test_a_reused_raw_request_rearms_the_drain_mark() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		c.resp.text('ok')
	})!
	mut chunk := ChunkReader{
		data: 'hi'.bytes()
		size: 1
	}
	mut raw := body_streaming_request(mut chunk, 2)
	raw.body_complete = true
	assert body_reply_text(app.serve(raw)) == 'ok'
	assert !raw.body_drained(), 'the mark of the previous request must not survive'
	assert raw.body_read == 0, 'the read count of the previous request must not survive'
}

fn test_a_buffered_body_over_the_limit_is_a_413() {
	app := body_app(4, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: '0123456789'.bytes()
		}
	}
	resp := app.serve(raw)
	assert resp.status == 413, 'expected 413, got ${resp.status}'
}

fn test_a_declared_body_over_the_limit_is_refused_before_it_is_read() {
	app := body_app(4, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	mut chunk := ChunkReader{
		data: '0123456789'.bytes()
		size: 3
	}
	raw := body_streaming_request(mut chunk, 10)
	resp := app.serve(raw)
	assert resp.status == 413, 'expected 413, got ${resp.status}'
	assert chunk.pos == 0, 'the declared length must be refused before a byte is read'
}

fn test_a_streamed_body_over_the_limit_is_a_413() {
	app := body_app(4, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	mut chunk := ChunkReader{
		data: '0123456789'.bytes()
		size: 3
	}
	raw := body_streaming_request(mut chunk, -1)
	resp := app.serve(raw)
	assert resp.status == 413, 'expected 413, got ${resp.status}'
}

fn test_a_reused_raw_request_reads_its_body_again() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: 'hi'.bytes()
		}
	}
	assert body_reply_text(app.serve(raw)) == 'hi'
	assert body_reply_text(app.serve(raw)) == 'hi', 'the dispatcher re-arms the body for the next request'
}

fn test_a_request_without_a_body_is_empty() {
	raw := &RawRequest{}
	assert raw.body_length() == 0
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	assert c.req.body_str()! == ''
	mut empty := Ctx{}
	assert empty.req.body_str()! == ''
	mut reader := empty.req.body_reader() or { panic(err) }
	assert body_read_all(mut reader) == ''
}

fn test_a_streamed_reader_over_the_limit_is_a_413() {
	app := body_app(4, fn (mut c Ctx) ! {
		mut reader := c.req.body_reader()!
		mut buf := []u8{len: 16}
		// The reader stops at the limit itself: the handler never sees the end of
		// the body, it sees the `413` the limiter returns.
		for {
			reader.read(mut buf)!
		}
	})!
	mut chunk := ChunkReader{
		data: '0123456789'.bytes()
		size: 3
	}
	resp := app.serve(body_streaming_request(mut chunk, -1))
	assert resp.status == 413, 'expected 413, got ${resp.status}'
	assert chunk.pos == 6, 'the limiter stops as soon as the limit is crossed'
}

fn test_a_body_longer_than_it_announced_is_read_whole() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	mut chunk := ChunkReader{
		data: '0123456789'.bytes()
		size: 3
	}
	resp := app.serve(body_streaming_request(mut chunk, 4))
	assert body_reply_text(resp) == '0123456789'
}

fn test_a_body_shorter_than_it_announced_is_read_whole() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	mut chunk := ChunkReader{
		data: '0123'.bytes()
		size: 3
	}
	resp := app.serve(body_streaming_request(mut chunk, 10))
	assert body_reply_text(resp) == '0123'
}

fn test_a_huge_declared_length_does_not_reserve_the_buffer() {
	app := body_app(16 << 20, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	mut chunk := ChunkReader{
		data: 'hi'.bytes()
		size: 2
	}
	if gc_heap_usage().total_bytes == 0 {
		eprintln('skipping: the heap is not accounted in this build')
		return
	}
	raw := body_streaming_request(mut chunk, 8 << 20)
	before := gc_heap_usage().total_bytes
	resp := app.serve(raw)
	after := gc_heap_usage().total_bytes
	assert body_reply_text(resp) == 'hi'
	// The length is the client's number, so it may not be reserved: the body is
	// two bytes and the buffer grows to that, not to eight megabytes.
	assert after - before < u64(1 << 20), 'a declared length reserved the buffer: ${after - before} bytes'
}

fn test_a_refused_body_is_not_marked_as_read() {
	app := body_app(4, fn (mut c Ctx) ! {})!
	raw := &RawRequest{
		source: Buffered{
			data: '0123456789'.bytes()
		}
	}
	mut c := Ctx{
		req: Request{
			raw:     raw
			app_ptr: app
		}
	}
	assert body_status_of(fn [mut c] () ! {
		c.req.body_str()!
	}) == 413
	assert body_status_of(fn [mut c] () ! {
		c.req.body_reader()!
	}) == 413, 'a refused body is still readable, so the second answer is not a 500'
}

fn test_a_reused_streamed_body_is_read_again() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_str()!)
	})!
	mut chunk := ChunkReader{
		data: 'hello'.bytes()
		size: 2
	}
	raw := body_streaming_request(mut chunk, -1)
	assert body_reply_text(app.serve(raw)) == 'hello'
	chunk.pos = 0
	assert body_reply_text(app.serve(raw)) == 'hello', 'the dispatcher re-arms a streamed body too'
}

// body_reply_text returns the text of a text body, or `''` for any other variant.
fn body_reply_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

// body_read_all reads a body source to the end.
fn body_read_all(mut reader BodyReader) string {
	mut out := []u8{}
	mut buf := []u8{len: 16}
	for {
		n := reader.read(mut buf) or {
			if err is io.Eof {
				break
			}
			panic(err)
		}
		if n == 0 {
			break
		}
		out << buf[..n]
	}
	return out.bytestr()
}

// JsonBodyUser is the decoded shape of the JSON body tests; the field names are
// the wire names.
struct JsonBodyUser {
	name string
	age  int
}

// json_body builds a context whose request carries `body` as JSON text.
fn json_body(body string) Ctx {
	return body_fixture(Buffered{
		data: body.bytes()
	})
}

// json_stream_body builds a context whose streamed request carries `body` in
// `size`-byte pieces.
fn json_stream_body(body string, size int) Ctx {
	return body_fixture(Streaming{
		reader: &ChunkReader{
			data: body.bytes()
			size: size
		}
		length: -1
	})
}

fn test_json_decodes_a_buffered_body() {
	mut c := json_body('{"name":"ada","age":36}')
	user := c.req.json[JsonBodyUser]()!
	assert user.name == 'ada'
	assert user.age == 36
}

fn test_json_decodes_a_streamed_body() {
	mut c := json_stream_body('{"name":"ada","age":36}', 5)
	user := c.req.json[JsonBodyUser]()!
	assert user.name == 'ada'
	assert user.age == 36
}

fn test_json_decodes_the_same_bytes_on_both_sources() {
	mut buffered := json_body('{"name":"ada","age":36}')
	mut streamed := json_stream_body('{"name":"ada","age":36}', 3)
	assert buffered.req.json[JsonBodyUser]()! == streamed.req.json[JsonBodyUser]()!
}

fn test_json_rejects_a_malformed_buffered_body() {
	mut c := json_body('{"name":')
	mut failed := false
	c.req.json[JsonBodyUser]() or {
		failed = true
		if err is HttpError {
			assert err.status == 400
			assert err.code == 'invalid_json'
			assert err.message != ''
		} else {
			assert false, 'a decoder failure must be the framework 400'
		}
	}
	assert failed, 'a malformed body must not decode'
}

fn test_json_rejects_a_malformed_streamed_body() {
	mut c := json_stream_body('{"name":', 2)
	mut failed := false
	c.req.json[JsonBodyUser]() or {
		failed = true
		if err is HttpError {
			assert err.status == 400
			assert err.code == 'invalid_json'
		} else {
			assert false, 'a decoder failure must be the framework 400'
		}
	}
	assert failed, 'a malformed body must not decode'
}

fn test_json_consumes_the_body_on_both_sources() {
	mut buffered := json_body('{"name":"ada","age":36}')
	buffered.req.json[JsonBodyUser]()!
	assert body_status_of(fn [mut buffered] () ! {
		buffered.req.body_str()!
	}) == 500

	mut streamed := json_stream_body('{"name":"ada","age":36}', 4)
	streamed.req.json[JsonBodyUser]()!
	assert body_status_of(fn [mut streamed] () ! {
		streamed.req.body_str()!
	}) == 500
}

fn test_json_after_another_reader_is_a_500() {
	mut c := json_body('{"name":"ada","age":36}')
	c.req.body_str()!
	assert body_status_of(fn [mut c] () ! {
		c.req.json[JsonBodyUser]()!
	}) == 500
}

fn test_json_honours_the_body_limit() {
	app := body_app(4, fn (mut c Ctx) ! {
		user := c.req.json[JsonBodyUser]()!
		c.resp.text(user.name)
	})!
	resp := app.serve(&RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: '{"name":"ada","age":36}'.bytes()
		}
	})
	assert resp.status == 413, 'expected 413, got ${resp.status}'
}

fn test_json_through_the_dispatcher() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		user := c.req.json[JsonBodyUser]()!
		c.resp.text('${user.name}:${user.age}')
	})!
	mut chunk := ChunkReader{
		data: '{"name":"ada","age":36}'.bytes()
		size: 3
	}
	raw := body_streaming_request(mut chunk, -1)
	assert body_reply_text(app.serve(raw)) == 'ada:36'
}

fn test_json_malformed_through_the_dispatcher_is_a_400() {
	app := body_app(1 << 20, fn (mut c Ctx) ! {
		user := c.req.json[JsonBodyUser]()!
		c.resp.text(user.name)
	})!
	raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: 'nope'.bytes()
		}
	}
	resp := app.serve(raw)
	assert resp.status == 400, 'expected 400, got ${resp.status}'
}

fn test_json_rejects_an_empty_body_on_both_sources() {
	mut buffered := json_body('')
	mut buffered_failed := false
	buffered.req.json[JsonBodyUser]() or {
		buffered_failed = true
		if err is HttpError {
			assert err.status == 400
			assert err.code == 'invalid_json'
		}
	}
	assert buffered_failed, 'an empty buffered body must not panic or decode'

	mut streamed := json_stream_body('', 1)
	mut streamed_failed := false
	streamed.req.json[JsonBodyUser]() or {
		streamed_failed = true
		if err is HttpError {
			assert err.status == 400
			assert err.code == 'invalid_json'
		}
	}
	assert streamed_failed, 'an empty streamed body must not decode'
}

fn test_json_accepts_a_body_exactly_at_the_limit() {
	body := '{"name":"ada","age":36}'
	app := body_app(i64(body.len), fn (mut c Ctx) ! {
		user := c.req.json[JsonBodyUser]()!
		c.resp.text(user.name)
	})!
	resp := app.serve(&RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: body.bytes()
		}
	})
	assert resp.status == 200, 'a body at the limit must decode, got ${resp.status}'
	assert body_reply_text(resp) == 'ada'
}

fn test_body_bytes_buffers_a_view_without_copying() {
	mut raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/body'.bytes()
		source: Buffered{
			data: 'hello'.bytes()
		}
	}
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	body := c.req.body_bytes()!
	assert body == 'hello'.bytes()
	match raw.source {
		Buffered {
			assert body.data == raw.source.data.data, 'a buffered body must be a view of the adapter buffer'
		}
		Streaming {
			assert false, 'the fixture is buffered'
		}
	}
	assert body_status_of(fn [mut c] () ! {
		c.req.body_bytes()!
	}) == 500
}

fn test_body_bytes_reads_a_stream_into_the_request_buffer() {
	mut chunk := ChunkReader{
		data: 'hello world'.bytes()
		size: 3
	}
	mut raw := body_streaming_request(mut chunk, 11)
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	body := c.req.body_bytes()!
	assert body == 'hello world'.bytes()
	assert c.req.cached_body == 'hello world'
	assert body_status_of(fn [mut c] () ! {
		c.req.body_bytes()!
	}) == 500
}

fn test_body_bytes_enforces_the_stream_limit() {
	app := body_app(4, fn (mut c Ctx) ! {
		c.resp.text(c.req.body_bytes()!.len)
	})!
	mut chunk := ChunkReader{
		data: 'hello world'.bytes()
		size: 3
	}
	resp := app.serve(body_streaming_request(mut chunk, -1))
	assert resp.status == 413
}

fn test_body_bytes_empty_body() {
	mut c := body_fixture(Buffered{
		data: []u8{}
	})
	assert c.req.body_bytes()!.len == 0
}
