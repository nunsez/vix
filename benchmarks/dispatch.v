module main

import io
import time
import vix

// Benchmark of one request through the in-process dispatch entry point: the
// limits, the match, the path values, the handler and the response. It is the
// cost a transport adapter pays per request on top of its own I/O, and the row a
// change to `App.serve_into` has to be measured against.
//
// The second app reads nothing — no header, no path value, no body — so its
// allocated bytes are the dispatcher's own floor. The param row is measured next
// to it because the decoded value is the handler's allocation, not the core's.
//
//	v -prod run benchmarks/dispatch.v

const iters = 200_000
const passes = 5

// State is the app struct the handler reaches through `ctx.app[T]()`, so the
// measurement covers the state lookup as well.
@[heap]
struct State {
mut:
	hits int
}

fn (mut s State) hit() {
	s.hits++
}

// dispatch_app builds an app with one route that takes a path value and echoes
// it, which is the smallest request that exercises every step of the dispatcher.
fn dispatch_app(state &State) !&vix.App {
	app := vix.new(state)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}', fn (mut c vix.Ctx) ! {
			c.app[State]().hit()
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

// append_i64 writes the decimal form of n into out without an intermediate
// string or allocation.
fn append_i64(mut out []u8, n i64) {
	mut mag := u64(0)
	if n < 0 {
		out << u8(`-`)
		mag = u64(-(n + 1)) + 1
	} else {
		mag = u64(n)
	}
	if mag == 0 {
		out << u8(`0`)
		return
	}
	mut buf := [20]u8{}
	mut i := 20
	for mag > 0 {
		i--
		buf[i] = u8(int(`0`) + int(mag % 10))
		mag /= 10
	}
	for j in i .. 20 {
		out << buf[j]
	}
}

// baseline_app is the zero-allocation GET /baseline11 shape: strict query
// integers parsed from raw bytes and the answer written into the reusable body
// buffer with no intermediate string.
fn baseline_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/baseline11', fn (mut c vix.Ctx) ! {
			a := c.req.query_i64('a') or { 0 }
			b := c.req.query_i64('b') or { 0 }
			c.resp.body_buf.clear()
			append_i64(mut c.resp.body_buf, a + b)
			c.resp.body = vix.Bytes{}
			c.resp.content_type = 'text/plain; charset=utf-8'
		})!
	})!
	return app
}

// baseline_post_app is the POST /baseline11 shape: the body integer is parsed
// by body_i64() and the answer is written into the reusable buffer.
fn baseline_post_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.post('/baseline11', fn (mut c vix.Ctx) ! {
			n := c.req.body_i64() or {
				c.resp.status(400)
				c.resp.text('the body is not an integer')
				return
			}
			a := c.req.query_i64('a') or { 0 }
			b := c.req.query_i64('b') or { 0 }
			c.resp.body_buf.clear()
			append_i64(mut c.resp.body_buf, a + b + n)
			c.resp.body = vix.Bytes{}
			c.resp.content_type = 'text/plain; charset=utf-8'
		})!
	})!
	return app
}

// StreamReader feeds a streamed body in pieces; its position is reset between
// requests so the benchmark can reuse one RawRequest.
struct StreamReader {
mut:
	data []u8
	pos  int
}

fn (mut r StreamReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	n := copy(mut buf, r.data[r.pos..])
	r.pos += n
	return n
}

// plain_app builds an app whose route reads nothing, so the row it serves is the
// allocation floor of the dispatcher and nothing else.
fn plain_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ping', fn (mut c vix.Ctx) ! {
			c.resp.text('pong')
		})!
	})!
	return app
}

// header_app reads one header through the copying accessor: the row prices the
// raw scan and the value copy.
fn header_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ping', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.header(.host))
		})!
	})!
	return app
}

// headers_app materializes the full request header list: the row prices the
// split and the copy of every key and value.
fn headers_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ping', fn (mut c vix.Ctx) ! {
			c.resp.text('${c.req.headers().len}')
		})!
	})!
	return app
}

// path_app reads the path through the copying accessor.
fn path_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ping', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.path())
		})!
	})!
	return app
}

// bench_ns serves `raw` for `passes` timed runs and prints the best. The first
// pass pays for the CPU frequency ramp, so it is not reported.
fn bench_ns(label string, app &vix.App, raw &vix.RawRequest, mut ctx vix.Ctx) {
	for _ in 0 .. 20_000 {
		app.serve_into(mut ctx, raw)
	}
	mut best := i64(0)
	for _ in 0 .. passes {
		sw := time.new_stopwatch()
		for _ in 0 .. iters {
			app.serve_into(mut ctx, raw)
		}
		ns := sw.elapsed().nanoseconds() / iters
		println('${label:-28s} ${ns:4d} ns/op')
		if best == 0 || ns < best {
			best = ns
		}
	}
	println('${label:-28s} ${best:4d} ns/op best')
}

// bench_bytes_stream is the streamed twin of bench_bytes: the reader position is
// reset before every request, so the row prices the body_i64 stream path alone.
fn bench_bytes_stream(label string, app &vix.App, mut reader StreamReader, raw &vix.RawRequest, mut ctx vix.Ctx) {
	if gc_heap_usage().total_bytes == 0 {
		println('${label:-28s} skipped: the heap is not accounted in this build')
		return
	}
	for _ in 0 .. 20_000 {
		reader.pos = 0
		app.serve_into(mut ctx, raw)
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. iters {
		reader.pos = 0
		app.serve_into(mut ctx, raw)
	}
	after := gc_heap_usage().total_bytes
	println('${label:-28s} ${f64(after - before) / iters:4.0f} B/op')
}

// bench_bytes prints the bytes one request allocates. `gc_heap_usage().total_bytes`
// is cumulative, so its delta over the loop is the allocation. A build that does
// not account the heap (`-gc none`, `-prealloc`) reports zero and the row is
// skipped instead of passed by construction (E85).
fn bench_bytes(label string, app &vix.App, raw &vix.RawRequest, mut ctx vix.Ctx) {
	if gc_heap_usage().total_bytes == 0 {
		println('${label:-25s} skipped: the heap is not accounted in this build')
		return
	}
	for _ in 0 .. 20_000 {
		app.serve_into(mut ctx, raw)
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. iters {
		app.serve_into(mut ctx, raw)
	}
	after := gc_heap_usage().total_bytes
	println('${label:-25s} ${f64(after - before) / iters:4.0f} B/op')
}

// read_app builds an app whose route reads the header list, takes two path
// values and stores one state value: the three request slices a request can grow.
// It is the row the pre-seed contract is measured on.
fn read_app(state &State) !&vix.App {
	app := vix.new(state)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}/posts/{post}', fn (mut c vix.Ctx) ! {
			headers := c.req.headers()
			c.req.set[State]('bench.state', c.app[State]())
			c.resp.text('${c.req.param('id')}/${c.req.param('post')}/${headers.len}')
		})!
	})!
	return app
}

// SliceHolder stands in for the adapter's per-worker scratch: it keeps the three
// request arrays between requests so the next one starts with the capacity.
struct SliceHolder {
mut:
	params  []vix.ParamKV
	headers []vix.HeaderKV
	state   []vix.StateKV
}

// serve_fresh serves one request through a fresh `Ctx`, which is what a transport
// adapter does. With `seeded` the three request slices are handed over from the
// holder and taken back, so only the arrays the request outgrew are allocated.
fn serve_fresh(app &vix.App, raw &vix.RawRequest, seeded bool, mut h SliceHolder) {
	mut ctx := vix.Ctx{}
	if seeded {
		ctx.req.params = h.params
		ctx.req.headers = h.headers
		ctx.req.state = h.state
	}
	app.serve_into(mut ctx, raw)
	if seeded {
		h.params = ctx.req.params
		h.headers = ctx.req.headers
		h.state = ctx.req.state
	}
}

// bench_bytes_fresh prints the bytes one fresh-`Ctx` request allocates. The
// difference between the seeded and unseeded row is the request slices.
fn bench_bytes_fresh(label string, app &vix.App, raw &vix.RawRequest, seeded bool, mut h SliceHolder) {
	if gc_heap_usage().total_bytes == 0 {
		println('${label:-34s} skipped: the heap is not accounted in this build')
		return
	}
	for _ in 0 .. 20_000 {
		serve_fresh(app, raw, seeded, mut h)
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. iters {
		serve_fresh(app, raw, seeded, mut h)
	}
	after := gc_heap_usage().total_bytes
	println('${label:-34s} ${f64(after - before) / iters:4.0f} B/op')
}

// bench_ns_fresh is the timed twin of bench_bytes_fresh: the same fresh-`Ctx`
// request, so the handover is priced in nanoseconds as well as in bytes. The
// first pass pays for the CPU frequency ramp and is printed with the rest, but
// only the best one is reported.
fn bench_ns_fresh(label string, app &vix.App, raw &vix.RawRequest, seeded bool, mut h SliceHolder) {
	for _ in 0 .. 20_000 {
		serve_fresh(app, raw, seeded, mut h)
	}
	mut best := i64(0)
	for _ in 0 .. passes {
		sw := time.new_stopwatch()
		for _ in 0 .. iters {
			serve_fresh(app, raw, seeded, mut h)
		}
		ns := sw.elapsed().nanoseconds() / iters
		println('${label:-34s} ${ns:4d} ns/op')
		if best == 0 || ns < best {
			best = ns
		}
	}
	println('${label:-34s} ${best:4d} ns/op best')
}

fn main() {
	state := &State{}
	app := dispatch_app(state)!
	raw := &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/users/42'.bytes()
	}
	mut ctx := vix.Ctx{}
	bench_ns('serve_into(mut ctx, raw)', app, raw, mut ctx)
	println('hits                      ${state.hits}')

	plain := plain_app()!
	plain_raw := &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/ping'.bytes()
	}
	mut plain_ctx := vix.Ctx{}
	bench_bytes('GET /ping (no reads)', plain, plain_raw, mut plain_ctx)
	bench_ns('GET /ping (no reads)', plain, plain_raw, mut plain_ctx)
	bench_bytes('GET /users/{id} (param)', app, raw, mut ctx)

	ping_raw := &vix.RawRequest{
		method:  'GET'.bytes()
		path:    '/ping'.bytes()
		headers: 'Accept: text/plain\r\nHost: example.com\r\nX-A: 1\r\n'.bytes()
	}
	header := header_app()!
	mut header_ctx := vix.Ctx{}
	bench_bytes('GET /ping (header(.host))', header, ping_raw, mut header_ctx)
	bench_ns('GET /ping (header(.host))', header, ping_raw, mut header_ctx)
	headers := headers_app()!
	mut headers_ctx := vix.Ctx{}
	bench_bytes('GET /ping (headers() 3)', headers, ping_raw, mut headers_ctx)
	bench_ns('GET /ping (headers() 3)', headers, ping_raw, mut headers_ctx)
	path := path_app()!
	mut path_ctx := vix.Ctx{}
	bench_bytes('GET /ping (path())', path, ping_raw, mut path_ctx)
	bench_ns('GET /ping (path())', path, ping_raw, mut path_ctx)

	baseline := baseline_app()!
	baseline_raw := &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/baseline11'.bytes()
		query:  'a=13&b=42'.bytes()
	}
	mut baseline_ctx := vix.Ctx{}
	bench_bytes('GET /baseline11 (query_i64)', baseline, baseline_raw, mut baseline_ctx)

	post := baseline_post_app()!
	post_raw := &vix.RawRequest{
		method: 'POST'.bytes()
		path:   '/baseline11'.bytes()
		query:  'a=13&b=42'.bytes()
		source: vix.BodySource(vix.Buffered{
			data: '20'.bytes()
		})
	}
	mut post_ctx := vix.Ctx{}
	bench_bytes('POST /baseline11 (body_i64)', post, post_raw, mut post_ctx)

	mut stream_reader := StreamReader{
		data: '20'.bytes()
	}
	stream_raw := &vix.RawRequest{
		method: 'POST'.bytes()
		path:   '/baseline11'.bytes()
		query:  'a=13&b=42'.bytes()
		source: vix.BodySource(vix.Streaming{
			reader: &stream_reader
			length: -1
		})
	}
	mut stream_ctx := vix.Ctx{}
	bench_bytes_stream('POST /baseline11 (stream)', post, mut stream_reader, stream_raw, mut stream_ctx)

	read := read_app(state)!
	read_raw := &vix.RawRequest{
		method:  'GET'.bytes()
		path:    '/users/42/posts/7'.bytes()
		headers: 'Accept: text/plain\r\nHost: example.com\r\n'.bytes()
	}
	mut holder := SliceHolder{}
	bench_bytes_fresh('read (fresh Ctx)', read, read_raw, false, mut holder)
	bench_bytes_fresh('read (fresh Ctx, seeded)', read, read_raw, true, mut holder)
	bench_ns_fresh('read ns (fresh Ctx)', read, read_raw, false, mut holder)
	bench_ns_fresh('read ns (fresh Ctx, seeded)', read, read_raw, true, mut holder)
}
