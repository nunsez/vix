// vtest vflags: -prealloc
module gzip

import compress.gzip as std_gzip
import vix
import vix.test

// GzipPreallocState is the application struct this file's routes use.
struct GzipPreallocState {}

// GzipPreallocCase is one route and the plain body it must decompress to.
struct GzipPreallocCase {
	path  string
	value string
}

// test_gzip_reuses_scratch_buffers_under_prealloc pins the arena rule: the
// Bytes output is request-scoped like body_buf, and the scratch keeps no slice
// into the arena, so repeated mixed Text and Bytes requests stay valid.
fn test_gzip_reuses_scratch_buffers_under_prealloc() {
	mut app := vix.new(&GzipPreallocState{})
	app.use(new(level: 1))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/short', fn (mut c vix.Ctx) ! {
			c.resp.html_bytes(fn (mut out []u8) ! {
				out << 'a'.repeat(400).bytes()
			})!
		})!
		r.get('/long', fn (mut c vix.Ctx) ! {
			c.resp.html_bytes(fn (mut out []u8) ! {
				out << 'b'.repeat(2000).bytes()
			})!
		})!
		r.get('/text', fn (mut c vix.Ctx) ! {
			c.resp.text('c'.repeat(400))
		})!
	})!
	mut client := test.new(app)
	cases := [GzipPreallocCase{'/short', 'a'.repeat(400)}, GzipPreallocCase{'/long', 'b'.repeat(2000)},
		GzipPreallocCase{'/text', 'c'.repeat(400)}]
	for _ in 0 .. 3 {
		for c in cases {
			r := client.header(.accept_encoding, 'gzip').get(c.path)
			assert r.header(.content_encoding) == 'gzip', '${c.path}: expected gzip, got "${r.header(.content_encoding)}"'
			plain := std_gzip.decompress(r.body()) or { panic(err.msg()) }
			assert plain.bytestr() == c.value, '${c.path}: the decompressed body does not match'
		}
	}
}
