module kit

import vix

// WorkerState is the application struct of this file. The tests drive the real
// dispatch through the kit, so `vix.new` needs a state pointer even when it holds
// nothing.
@[heap]
struct WorkerState {}

// worker_app builds the application the tests serve: a route with two path
// values, a header read and one state entry, so the three request slices the
// worker seeds are all used.
fn worker_app() !&vix.App {
	app := vix.new(&WorkerState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}/posts/{post}', fn (mut c vix.Ctx) ! {
			headers := c.req.headers()
			c.req.set[WorkerState]('worker', &WorkerState{})
			c.resp.append_header(.etag, 'W/"1"')!
			c.resp.text('${c.req.param('id')}/${c.req.param('post')}/${headers.len}')
		})!
	})!
	return app
}

// serve_path drives one request the way an adapter does — seed, dispatch, store,
// serialize — and leaves the bytes in `out`.
fn serve_path(app &vix.App, path string, mut w Worker, mut out []u8) {
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		path:    path.bytes()
		headers: 'Accept: text/plain\r\nHost: example.com\r\n'.bytes()
	}
	mut c := vix.Ctx{}
	w.seed(mut c)
	app.serve_into(mut c, raw)
	w.store(&c)
	out.clear()
	write_response(mut out, &c, raw.method)
}

// serve_once drives the path-value route through the kit.
fn serve_once(app &vix.App, mut w Worker, mut out []u8) {
	serve_path(app, '/users/42/posts/7', mut w, mut out)
}

// worker_bytes_app answers with a `Bytes` body, so the body buffer is exercised
// through the same seed-store path as the header block.
fn worker_bytes_app() !&vix.App {
	app := vix.new(&WorkerState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/bytes', fn (mut c vix.Ctx) ! {
			c.resp.bytes(fn (mut out []u8) ! {
				out << 'hello'.bytes()
			})!
		})!
	})!
	return app
}

// worker_large_bytes_app answers with a body larger than a small retention limit,
// so the cleanup path in `store` can be exercised while the response still writes.
fn worker_large_bytes_app() !&vix.App {
	app := vix.new(&WorkerState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/large', fn (mut c vix.Ctx) ! {
			c.resp.bytes(fn (mut out []u8) ! {
				out << 'x'.repeat(128).bytes()
			})!
		})!
	})!
	return app
}

// test_a_worker_serves_one_request_through_the_kit is the shape a second adapter
// needs from the kit: a worker seeds a fresh context, the application fills it and
// the serializer writes the response into a connection-like buffer, with no
// adapter-specific code in between.
fn test_a_worker_serves_one_request_through_the_kit() {
	app := worker_app()!
	mut w := new_worker()
	mut out := []u8{}
	serve_once(app, mut w, mut out)
	response := out.bytestr()
	assert response.starts_with('HTTP/1.1 200 OK\r\n'), response
	assert response.ends_with('\r\n\r\n42/7/2'), response
}

// test_the_worker_keeps_the_arrays_between_requests pins the contract the seeding
// exists for: the second request on a worker appends into the same arrays, so a
// request costs no slice growth.
fn test_the_worker_keeps_the_arrays_between_requests() {
	app := worker_app()!
	mut w := new_worker()
	mut out := []u8{}
	serve_once(app, mut w, mut out)
	assert w.param_kvs.len == 2, 'expected two path values, got ${w.param_kvs.len}'
	assert w.header_kvs.len == 2, 'expected two header entries, got ${w.header_kvs.len}'
	assert w.state_kvs.len == 1, 'expected one state entry, got ${w.state_kvs.len}'
	assert w.headers.len > 0, 'expected a response header block'
	params := w.param_kvs.data
	headers := w.header_kvs.data
	state := w.state_kvs.data
	block := w.headers.data
	serve_once(app, mut w, mut out)
	assert w.param_kvs.data == params, 'expected the path-value array to be reused'
	assert w.header_kvs.data == headers, 'expected the header array to be reused'
	assert w.state_kvs.data == state, 'expected the state array to be reused'
	assert w.headers.data == block, 'expected the header block to be reused'
}

// test_the_worker_keeps_the_body_buffer_between_requests pins the other reusable
// response buffer: a Bytes body grows the worker's buffer once and the next
// request appends into the same memory.
fn test_the_worker_keeps_the_body_buffer_between_requests() {
	app := worker_bytes_app()!
	mut w := new_worker()
	mut out := []u8{}
	serve_path(app, '/bytes', mut w, mut out)
	assert w.body_buf.len == 5, 'expected a five-byte body buffer, got ${w.body_buf.len}'
	assert out.bytestr().ends_with('\r\n\r\nhello'), out.bytestr()
	ptr := w.body_buf.data
	serve_path(app, '/bytes', mut w, mut out)
	assert w.body_buf.data == ptr, 'expected the body buffer to be reused'
}

// test_the_worker_drops_a_body_buffer_over_the_limit checks that an oversized
// retained capacity is released after the response, while the response itself is
// still serialized from the context's slice.
fn test_the_worker_drops_a_body_buffer_over_the_limit() {
	app := worker_bytes_app()!
	large := worker_large_bytes_app()!
	mut w := new_worker(body_buffer_max: 32)
	mut out := []u8{}
	serve_path(app, '/bytes', mut w, mut out)
	assert w.body_buf.len == 5, 'a small body should stay below the limit'
	serve_path(large, '/large', mut w, mut out)
	assert out.bytestr().ends_with('\r\n\r\n' + 'x'.repeat(128)), out.bytestr()
	assert w.body_buf.len == 0, 'an oversized body buffer must not be kept, got ${w.body_buf.cap} bytes'
	serve_path(app, '/bytes', mut w, mut out)
	assert out.bytestr().ends_with('\r\n\r\nhello'), out.bytestr()
}

// test_free_empties_the_reusable_slices checks that a worker releases its arrays
// when its execution lane stops, under both GC and no-GC builds.
fn test_free_empties_the_reusable_slices() {
	mut w := new_worker(WorkerOpts{})
	mut out := []u8{}
	serve_path(worker_app()!, '/users/42/posts/7', mut w, mut out)
	assert w.headers.len > 0
	w.free()
	assert w.headers.len == 0 && w.body_buf.len == 0
	assert w.header_kvs.len == 0 && w.param_kvs.len == 0 && w.state_kvs.len == 0
}

fn test_worker_reuses_the_file_buffer() {
	mut w := new_worker(WorkerOpts{})
	first := w.file_buffer(1024)
	assert first.len >= 1024
	again := w.file_buffer(512)
	assert again.len == first.len, 'expected the same buffer length, got ${again.len}'
	assert again.data == first.data, 'expected the same buffer, got another allocation'
	grown := w.file_buffer(2048)
	assert grown.len >= 2048
	w.free()
}
