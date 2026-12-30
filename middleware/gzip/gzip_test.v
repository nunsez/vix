module gzip

import compress.gzip as std_gzip
import io
import vix
import vix.test

// GzipState is the application struct the middleware tests hand to `vix.new`.
struct GzipState {}

// GzipVaryCase is one existing Vary value that already covers gzip, so the
// middleware must leave it as the only value.
struct GzipVaryCase {
	path  string
	value string
}

const gzip_vary_cases = [
	GzipVaryCase{'/vary-whitespace', 'Origin ,\tAccept-Encoding'},
	GzipVaryCase{'/vary-star-list', 'Origin, *'},
	GzipVaryCase{'/vary-empty-token', 'Origin,,Accept-Encoding'},
]

// gzip_app builds an application with the middleware installed globally and
// routes for a large body, a small body, an already encoded body, a stream and
// an existing Vary header.
fn gzip_app() !&vix.App {
	mut app := vix.new(&GzipState{})
	app.use(new())
	app.routes(fn (mut r vix.Router) ! {
		r.get('/large', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
		})!
		r.get('/small', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.get('/bytes', fn (mut c vix.Ctx) ! {
			c.resp.html_bytes(fn (mut out []u8) ! {
				out << 'a'.repeat(400).bytes()
			})!
		})!
		r.post('/view', fn (mut c vix.Ctx) ! {
			body := c.req.body_bytes()!
			c.resp.bytes_view(body)
			c.resp.set_header(.content_type, 'text/plain')!
		})!
		r.get('/encoded', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.content_encoding, 'br')!
		})!
		r.get('/stream', fn (mut c vix.Ctx) ! {
			c.resp.stream(fn (mut w io.Writer) ! {
				w.write('a'.repeat(400).bytes())!
			})
		})!
		r.get('/vary', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, 'Origin')!
		})!
		r.get('/vary-exists', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, 'Accept-Encoding')!
		})!
		r.get('/vary-star', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, '*')!
		})!
		r.get('/vary-list', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, 'Origin, accept-encoding')!
		})!
		r.get('/vary-multi', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.append_header(.vary, 'Origin')!
			c.resp.append_header(.vary, 'Accept-Encoding')!
		})!
		r.get('/vary-whitespace', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, 'Origin ,\tAccept-Encoding')!
		})!
		r.get('/vary-star-list', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, 'Origin, *')!
		})!
		r.get('/vary-empty-token', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.vary, 'Origin,,Accept-Encoding')!
		})!
		r.get('/json-case', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.content_type, 'APPLICATION/JSON')!
		})!
		r.get('/json-padded', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.content_type, '  APPLICATION/JSON  ')!
		})!
		r.get('/encoded-empty', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.content_encoding, '')!
		})!
		r.get('/binary', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
			c.resp.set_header(.content_type, 'application/octet-stream')!
		})!
		r.get('/reset', fn (mut c vix.Ctx) ! {
			c.resp.status(205)
			c.resp.text('a'.repeat(400))
		})!
	})!
	return app
}

fn test_gzip_compresses_when_accepted() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'br, gzip').get('/large')
	assert r.status() == 200
	assert r.header(.content_encoding) == 'gzip'
	assert r.header(.vary).contains('Accept-Encoding')
	plain := std_gzip.decompress(r.body()) or { panic(err.msg()) }
	assert plain.bytestr() == 'a'.repeat(400)
}

fn test_gzip_compresses_a_borrowed_bytes_view() {
	app := gzip_app()!
	mut client := test.new(app)
	body := 'a'.repeat(400)
	r := client.header(.accept_encoding, 'gzip').body(body.bytes()).post('/view')
	assert r.status() == 200
	assert r.header(.content_encoding) == 'gzip'
	plain := std_gzip.decompress(r.body()) or { panic(err.msg()) }
	assert plain.bytestr() == body
}

fn test_gzip_skips_without_accept_encoding() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.get('/large')
	assert r.header(.content_encoding) == ''
	assert r.text() == 'a'.repeat(400)
	assert r.header(.vary).contains('Accept-Encoding')
}

fn test_gzip_honours_q_zero() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip;q=0, *;q=1').get('/large')
	assert r.header(.content_encoding) == ''
	assert r.text() == 'a'.repeat(400)
}

fn test_gzip_accepts_a_wildcard() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, '*').get('/large')
	assert r.header(.content_encoding) == 'gzip'
	plain := std_gzip.decompress(r.body()) or { panic(err.msg()) }
	assert plain.bytestr() == 'a'.repeat(400)
}

fn test_gzip_skips_a_small_body() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/small')
	assert r.header(.content_encoding) == ''
	assert r.header(.vary) == ''
	assert r.text() == 'ok'
}

fn test_gzip_skips_an_already_encoded_body() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/encoded')
	assert r.header(.content_encoding) == 'br'
	assert r.text() == 'a'.repeat(400)
}

fn test_gzip_leaves_a_stream_alone() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/stream')
	assert r.raw().body is vix.Stream
	assert r.header(.content_encoding) == ''
	assert r.header(.vary) == ''
	assert r.stream() or { panic(err.msg()) } == 'a'.repeat(400)
}

fn test_gzip_keeps_an_existing_vary_header() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/vary')
	values := r.header_values(.vary)
	assert values.len == 2, 'expected Origin and Accept-Encoding, got ${values}'
	assert values[0] == 'Origin'
	assert values[1] == 'Accept-Encoding'
}

fn test_gzip_does_not_duplicate_accept_encoding_in_vary() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/vary-exists')
	values := r.header_values(.vary)
	assert values.len == 1, 'expected one Vary value, got ${values}'
	assert values[0] == 'Accept-Encoding'
}

fn test_gzip_accepts_x_gzip_and_ignores_case() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'GZIP; q=0.5').get('/large')
	assert r.header(.content_encoding) == 'gzip'
	x := client.header(.accept_encoding, 'x-gzip').get('/large')
	assert x.header(.content_encoding) == 'gzip'
}

fn test_gzip_honours_a_zero_with_whitespace() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip; q = 0.000').get('/large')
	assert r.header(.content_encoding) == ''
	assert r.text() == 'a'.repeat(400)
}

fn test_gzip_skips_a_non_compressible_content_type() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/binary')
	assert r.header(.content_encoding) == ''
	assert r.header(.vary) == ''
	assert r.text() == 'a'.repeat(400)
}

fn test_gzip_skips_a_205_response() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/reset')
	assert r.status() == 205
	assert r.header(.content_encoding) == ''
	assert r.text() == 'a'.repeat(400)
}

fn test_gzip_does_not_add_vary_after_a_star() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/vary-star')
	values := r.header_values(.vary)
	assert values.len == 1, 'expected one Vary value, got ${values}'
	assert values[0] == '*'
}

fn test_gzip_finds_accept_encoding_in_a_vary_list() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/vary-list')
	values := r.header_values(.vary)
	assert values.len == 1, 'expected one Vary value, got ${values}'
	assert values[0] == 'Origin, accept-encoding'
}

fn test_gzip_finds_accept_encoding_in_a_repeated_vary_header() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/vary-multi')
	values := r.header_values(.vary)
	assert values.len == 2, 'expected two Vary values, got ${values}'
	assert values[0] == 'Origin'
	assert values[1] == 'Accept-Encoding'
}

fn test_gzip_checks_an_explicit_content_type_case_insensitively() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/json-case')
	assert r.header(.content_encoding) == 'gzip'
	padded := client.header(.accept_encoding, 'gzip').get('/json-padded')
	assert padded.header(.content_encoding) == 'gzip'
}

@[assert_continues]
fn test_gzip_keeps_vary_lists_that_already_allow_encoding() {
	app := gzip_app()!
	mut client := test.new(app)
	for c in gzip_vary_cases {
		r := client.header(.accept_encoding, 'gzip').get(c.path)
		values := r.header_values(.vary)
		assert values.len == 1, '${c.path}: expected one Vary value, got ${values}'
		assert values[0] == c.value, '${c.path}: expected "${c.value}", got "${values[0]}"'
	}
}

fn test_gzip_compresses_when_content_encoding_is_empty() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/encoded-empty')
	assert r.header(.content_encoding) == 'gzip'
	assert r.header(.vary).contains('Accept-Encoding')
}

fn test_gzip_does_not_copy_a_text_body() {
	mut raw := []u8{len: 1024}
	for i in 0 .. raw.len {
		raw[i] = u8((i * 73 + 41) % 256)
	}
	body := raw.bytestr()
	mut app := vix.new(&GzipState{})
	app.use(new())
	app.routes(fn [body] (mut r vix.Router) ! {
		r.get('/large', fn [body] (mut c vix.Ctx) ! {
			c.resp.text(body)
		})!
		r.get('/bytes', fn [body] (mut c vix.Ctx) ! {
			c.resp.body_buf.clear()
			c.resp.body_buf << unsafe { body.str.vbytes(body.len) }
			c.resp.body = vix.Bytes{}
			c.resp.content_type = 'text/plain; charset=utf-8'
		})!
	})!
	mut client := test.new(app)
	client.header(.accept_encoding, 'gzip').get('/large')
	client.header(.accept_encoding, 'gzip').get('/bytes')
	if gc_heap_usage().total_bytes == 0 {
		eprintln('skipping: the heap is not accounted in this build')
		return
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. 100 {
		client.header(.accept_encoding, 'gzip').get('/large')
	}
	after_text := gc_heap_usage().total_bytes
	for _ in 0 .. 100 {
		client.header(.accept_encoding, 'gzip').get('/bytes')
	}
	after_bytes := gc_heap_usage().total_bytes
	text_alloc := after_text - before
	bytes_alloc := after_bytes - after_text
	// The two paths differ by the response buffer capacity and the allocator's
	// growth steps, which is a small per-request noise next to the 1024 B body a
	// copy would add. A quarter of the body per request still catches that copy.
	noise := 100 * (raw.len / 4)
	assert text_alloc <= bytes_alloc + noise, 'the text body allocated more than a bytes body: text ${text_alloc} B vs bytes ${bytes_alloc} B'
}

fn test_gzip_compresses_a_bytes_body() {
	app := gzip_app()!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/bytes')
	assert r.status() == 200
	assert r.header(.content_encoding) == 'gzip'
	assert r.header(.vary).contains('Accept-Encoding')
	assert r.raw().body is vix.Text, 'snapshot materializes the bytes body'
	plain := std_gzip.decompress(r.body()) or { panic(err.msg()) }
	assert plain.bytestr() == 'a'.repeat(400)
}

fn test_gzip_reuses_scratch_across_requests() {
	mut app := vix.new(&GzipState{})
	app.use(new(level: 1))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/text-short', fn (mut c vix.Ctx) ! {
			c.resp.text('a'.repeat(400))
		})!
		r.get('/text-long', fn (mut c vix.Ctx) ! {
			c.resp.text('b'.repeat(2000))
		})!
		r.get('/bytes-short', fn (mut c vix.Ctx) ! {
			c.resp.html_bytes(fn (mut out []u8) ! {
				out << 'c'.repeat(400).bytes()
			})!
		})!
		r.get('/bytes-long', fn (mut c vix.Ctx) ! {
			c.resp.html_bytes(fn (mut out []u8) ! {
				out << 'd'.repeat(2000).bytes()
			})!
		})!
	})!
	mut client := test.new(app)
	cases := [GzipVaryCase{'/text-short', 'a'.repeat(400)},
		GzipVaryCase{'/text-long', 'b'.repeat(2000)}, GzipVaryCase{'/bytes-short', 'c'.repeat(400)},
		GzipVaryCase{'/bytes-long', 'd'.repeat(2000)}]
	for _ in 0 .. 3 {
		for c in cases {
			r := client.header(.accept_encoding, 'gzip').get(c.path)
			assert r.status() == 200, '${c.path}: expected 200, got ${r.status()}'
			assert r.header(.content_encoding) == 'gzip', '${c.path}: expected gzip, got "${r.header(.content_encoding)}"'
			plain := std_gzip.decompress(r.body()) or { panic(err.msg()) }
			assert plain.bytestr() == c.value, '${c.path}: the decompressed body does not match'
		}
	}
}

fn test_gzip_scratch_buffer_limit_drops_oversized_buffers() {
	mut capped := CompressorScratch{
		scratch_buffer_max: 16
		out:                []u8{len: 32}
	}
	capped.reset()
	assert capped.out.len == 0 && capped.out.cap == 0, 'expected the oversized buffer to be dropped, got cap ${capped.out.cap}'

	mut kept := CompressorScratch{
		scratch_buffer_max: 64
		out:                []u8{len: 32}
	}
	ptr := kept.out.data
	kept.reset()
	assert kept.out.len == 0, 'expected the buffer to be cleared, got len ${kept.out.len}'
	assert kept.out.cap >= 32 && kept.out.data == ptr, 'expected the in-limit buffer to keep its capacity'

	mut unbounded := CompressorScratch{
		out: []u8{len: 32}
	}
	unbounded.reset()
	assert unbounded.out.len == 0 && unbounded.out.cap >= 32, 'expected zero to keep the buffer unbounded'
}

fn test_gzip_rejects_a_negative_scratch_buffer_max() {
	mut panicked := false
	panics(&panicked, fn () {
		_ := new(scratch_buffer_max: -1)
	})
	assert panicked, 'expected a panic for a negative scratch_buffer_max'
}

fn test_gzip_rejects_an_invalid_level() {
	mut panicked := false
	panics(&panicked, fn () {
		_ := new(level: 10)
	})
	assert panicked, 'expected a panic for a level above 9'
	mut negative := false
	panics(&negative, fn () {
		_ := new(level: -1)
	})
	assert negative, 'expected a panic for a negative level'
}

fn test_gzip_requires_an_app_owned_router() {
	mut panicked := false
	panics(&panicked, fn () {
		mut r := vix.new_router()
		r.group('/api', fn (mut g vix.Group) ! {
			g.use(new())
			g.get('/x', fn (mut c vix.Ctx) ! {
				c.resp.text('ok')
			})!
		})!
	})
	assert panicked, 'gzip on a standalone Router without an App must panic'
}

fn test_gzip_default_level_is_four() {
	mut raw := []u8{}
	for i in 0 .. 200 {
		raw << '{"id":${i},"name":"Alpha Widget ${i}","category":"electronics","price":${328 + i % 7},"quantity":${15 + i % 3},"active":true,"tags":["fast","new"],"rating":{"score":48,"count":127},"total":${328 * 15 + i}},'
			.bytes()
	}
	body := raw.bytestr()
	packed := fn [body] (opts GzipOpts) []u8 {
		mut app := vix.new(&GzipState{})
		app.use(new(opts))
		app.routes(fn [body] (mut r vix.Router) ! {
			r.get('/body', fn [body] (mut c vix.Ctx) ! {
				c.resp.text(body)
			})!
		})!
		mut client := test.new(app)
		return client.header(.accept_encoding, 'gzip').get('/body').body()
	}
	default_body := packed(GzipOpts{})
	level4_body := packed(GzipOpts{ level: 4 })
	level6_body := packed(GzipOpts{ level: 6 })
	assert default_body == level4_body, 'the default gzip level must match level 4'
	assert default_body != level6_body, 'the test body must distinguish level 4 from level 6'
}

fn test_gzip_falls_back_when_compression_would_grow() {
	mut seed := u32(0x9e3779b9)
	mut raw := []u8{len: 1024}
	for i in 0 .. raw.len {
		seed = seed * 1664525 + 1013904223
		raw[i] = u8(seed >> 16)
	}
	body := raw.bytestr()
	mut app := vix.new(&GzipState{})
	app.use(new())
	app.routes(fn [raw, body] (mut r vix.Router) ! {
		r.get('/text', fn [body] (mut c vix.Ctx) ! {
			c.resp.text(body)
		})!
		r.get('/bytes', fn [raw] (mut c vix.Ctx) ! {
			c.resp.html_bytes(fn [raw] (mut out []u8) ! {
				out << raw
			})!
		})!
	})!
	mut client := test.new(app)
	text := client.header(.accept_encoding, 'gzip').get('/text')
	assert text.status() == 200
	assert text.header(.content_encoding) == ''
	assert text.header(.vary).contains('Accept-Encoding')
	assert text.text() == body
	bytes := client.header(.accept_encoding, 'gzip').get('/bytes')
	assert bytes.status() == 200
	assert bytes.header(.content_encoding) == ''
	assert bytes.header(.vary).contains('Accept-Encoding')
	assert bytes.body() == raw
}

// panics reports whether `f` panicked. `recover()` must be called directly in a
// defer block, and a function that recovers returns the zero value of its result
// type, so the answer travels through a pointer.
fn panics(out &bool, f fn ()) {
	defer {
		if _ := recover() {
			unsafe {
				*out = true
			}
		}
	}
	f()
}
