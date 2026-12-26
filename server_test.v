module vix

import io
import os
import sync
import sync.stdatomic
import time

// C.raise sends a signal to the calling thread, which is how the test triggers the
// termination path without a shell.
fn C.raise(sig int) int

// ServerState is the app struct of this file. The fake adapter serves a request
// through the real chain, so a hit here proves the request reached the user's
// state.
@[heap]
struct ServerState {
mut:
	hits int
}

fn (mut s ServerState) hit() {
	s.hits++
}

// FakeServer is the test adapter: it serves the requests queued in `requests` in
// process, records every response the application produced and keeps the
// settings `App.run` handed it. It is what proves that `run` dispatches to the
// adapter it was given without a socket.
//
// It lives here rather than in its own file because V compiles every `_test.v`
// file separately, so a helper cannot be shared between them.
struct FakeServer {
mut:
	mu        sync.Mutex
	requests  []&RawRequest
	responses []Reply
	opts      Options
	active    int
	stopped   u64 // atomic: `shutdown` runs on the goroutine that calls `stop`
}

fn (mut f FakeServer) run(app &App, opts Options) ! {
	f.opts = opts
	for raw in f.requests {
		f.mu.lock()
		if stdatomic.load_u64(&f.stopped) != 0 {
			f.mu.unlock()
			return
		}
		f.active++
		f.mu.unlock()
		resp := app.serve(raw)
		// A transport that reuses a connection drains what the handler left of a
		// streamed body, exactly as the `Server` contract requires.
		if !raw.body_drained() {
			raw.discard_body(f.opts.limits)!
		}
		f.mu.lock()
		f.responses << resp
		f.active--
		f.mu.unlock()
	}
}

// shutdown stops the request loop and waits for the request it is serving, which
// is the quiescence the `Server` contract promises. A stuck request makes the
// wait expire with an error.
fn (mut f FakeServer) shutdown(timeout time.Duration) ! {
	deadline := time.sys_mono_now() + u64(if timeout > 0 { timeout } else { 0 })
	f.mu.lock()
	stdatomic.store_u64(&f.stopped, 1)
	f.mu.unlock()
	for {
		f.mu.lock()
		active := f.active
		f.mu.unlock()
		if active == 0 {
			return
		}
		if time.sys_mono_now() >= deadline {
			return error('fake shutdown timed out with ${active} requests in flight')
		}
		time.sleep(time.millisecond)
	}
}

// BlockingServer is the adapter that stays in `run` until `shutdown` is called,
// which is what a transport does: the accept loop ends when the server is told to
// stop. It is how a test drives `run`, the signal path and the shutdown wait
// without a socket.
struct BlockingServer {
mut:
	started   chan bool
	closed    chan bool
	shutdowns u64 // atomic
	timeout   time.Duration
}

fn (mut b BlockingServer) run(_ &App, _ Options) ! {
	b.started <- true
	_ := <-b.closed
}

fn (mut b BlockingServer) shutdown(timeout time.Duration) ! {
	b.timeout = timeout
	if stdatomic.fetch_add_u64(&b.shutdowns, 1) == 0 {
		b.closed <- true
	}
}

// serve_async serves one request on its own goroutine and reports the response.
fn serve_async(app &App, raw &RawRequest, done chan Reply) {
	done <- app.serve(raw)
}

// run_async runs the app with `server` on its own goroutine, the way `main` does,
// and reports when the adapter returned.
fn run_async(app &App, server Server, done chan bool) {
	app.run(server) or { eprintln('run failed: ${err.msg()}') }
	done <- true
}

// stop_async stops the app on its own goroutine, so a test can keep the
// application's own thread free for the in-flight request.
fn stop_async(app &App, done chan bool) {
	app.stop() or { eprintln('stop failed: ${err.msg()}') }
	done <- true
}

// serve_with_headers serves a request through its own context and returns the
// response together with the header block the chain wrote.
fn serve_with_headers(app &App, raw &RawRequest) (Reply, []u8) {
	mut c := Ctx{}
	app.serve_into(mut c, raw)
	return c.resp.snapshot(), c.resp.headers.clone()
}

// wait_until polls `check` until it is true or the deadline passes. The shutdown
// path is asynchronous by design, so a test cannot assert on it in one line.
fn wait_until(check fn () bool, timeout time.Duration) bool {
	deadline := time.sys_mono_now() + u64(timeout)
	for time.sys_mono_now() < deadline {
		if check() {
			return true
		}
		time.sleep(2 * time.millisecond)
	}
	return check()
}

// server_app returns an app with one route that records a hit and echoes the
// request identity the dispatcher resolved.
fn server_app(state &ServerState) !&App {
	app := new(state)
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.app[ServerState]().hit()
			c.resp.text('${c.req.method().str()} ${c.req.route()}')
		})!
	})!
	return app
}

// server_request builds the adapter-side request the fake adapter serves.
fn server_request(method string, path string) &RawRequest {
	return &RawRequest{
		method: method.bytes()
		path:   path.bytes()
	}
}

// ServerReader is a streamed body the fake adapter hands to the application. It
// lives here because V compiles every `_test.v` file separately, so it cannot
// reuse the chunk reader of `body_test.v`.
struct ServerReader {
mut:
	data []u8
	pos  int
}

fn (mut r ServerReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	n := copy(mut buf, r.data[r.pos..])
	r.pos += n
	return n
}

fn test_the_adapter_drains_a_body_the_handler_ignored() {
	app := new(&ServerState{})
	app.routes(fn (mut r Router) ! {
		r.post('/upload', fn (mut c Ctx) ! {
			c.resp.text('ignored')
		})!
	})!
	mut body := ServerReader{
		data: 'hello'.bytes()
	}
	server := &FakeServer{
		requests: [&RawRequest{
			method: 'POST'.bytes()
			path:   '/upload'.bytes()
			source: Streaming{
				reader: &body
				length: 5
			}
		}]
	}
	app.run(server)!
	assert server.responses.len == 1, 'expected one response, got ${server.responses.len}'
	assert server.responses[0].status == 200, 'expected 200, got ${server.responses[0].status}'
	assert body.pos == body.data.len, 'the adapter must drain the body the handler did not read'
}

// server_body_text returns the text of a text body, or `''` for any other
// variant.
fn server_body_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn test_run_dispatches_to_the_given_adapter() {
	state := &ServerState{}
	app := server_app(state)!
	server := &FakeServer{
		requests: [server_request('GET', '/users')]
	}
	app.run(server)!
	assert server.responses.len == 1, 'expected one response, got ${server.responses.len}'
	assert server_body_text(server.responses[0]) == 'GET /users', server_body_text(server.responses[0])
	assert state.hits == 1
}

fn test_run_hands_the_configured_options_to_the_adapter() {
	app := server_app(&ServerState{})!
	app.listen(':8080').configure(workers: 4)
	server := &FakeServer{}
	app.run(server)!
	assert server.opts.addr == ':8080', server.opts.addr
	assert server.opts.workers == 4, 'expected 4, got ${server.opts.workers}'
}

fn test_listen_and_configure_do_not_reset_each_other() {
	first := server_app(&ServerState{})!
	first.listen(':8080').configure(Options{ workers: 2 })
	assert first.opts.addr == ':8080', first.opts.addr
	assert first.opts.workers == 2, 'expected 2, got ${first.opts.workers}'
	second := server_app(&ServerState{})!
	second.configure(Options{ workers: 3 }).listen(':8081')
	assert second.opts.addr == ':8081', second.opts.addr
	assert second.opts.workers == 3, 'expected 3, got ${second.opts.workers}'
}

// The two cases below are the only ones that touch the process environment: they
// prove that `run` resolves it at all. Every rule of the resolution itself is
// checked against an injected lookup in `options_test.v`, which needs no global
// state.
fn test_run_reads_the_environment_and_code_wins() {
	os.setenv('VIX_ADDR', ':9000', true)
	app := server_app(&ServerState{})!
	app.listen(':8080')
	server := &FakeServer{}
	app.run(server)!
	os.unsetenv('VIX_ADDR')
	assert server.opts.addr == ':8080', server.opts.addr
}

fn test_run_reports_a_broken_environment() {
	os.setenv('VIX_WORKERS', 'many', true)
	app := server_app(&ServerState{})!
	app.run(&FakeServer{}) or {
		os.unsetenv('VIX_WORKERS')
		assert err.msg().contains('VIX_WORKERS'), err.msg()
		return
	}
	os.unsetenv('VIX_WORKERS')
	assert false, 'a malformed VIX_WORKERS must fail the start'
}

fn test_run_rejects_an_invalid_worker_count() {
	app := server_app(&ServerState{})!
	app.configure(workers: -1)
	app.run(&FakeServer{}) or {
		assert err.msg().contains('Options.workers'), err.msg()
		return
	}
	assert false, 'a negative worker count must fail the start'
}

// slow_app returns an app whose `/slow` route blocks until the test sends on
// slow_app returns an app whose `/slow` route blocks until the test sends on
// `released`, so a shutdown has an in-flight request to wait for.
fn slow_app(state &ServerState, started chan bool, released chan bool) !&App {
	app := new(state)
	app.routes(fn [started, released] (mut r Router) ! {
		r.get('/slow', fn [started, released] (mut c Ctx) ! {
			started <- true
			_ := <-released
			c.app[ServerState]().hit()
			c.resp.text('slow')
		})!
		r.get('/users', fn (mut c Ctx) ! {
			c.app[ServerState]().hit()
			c.resp.text('users')
		})!
	})!
	return app
}

// panicking_middleware is the middleware that proves the panic guard covers the chain and not
// only the handler.
fn panicking_middleware() Middleware {
	return middleware(fn (_ Handler) Handler {
		return fn (mut c Ctx) ! {
			panic('middleware boom')
		}
	})
}

fn test_stop_refuses_a_new_request() {
	state := &ServerState{}
	app := server_app(state)!
	app.stop()!
	resp := app.serve(server_request('GET', '/users'))
	assert resp.status == 503, 'expected 503, got ${resp.status}'
	assert server_body_text(resp).contains('shutting_down'), server_body_text(resp)
	assert state.hits == 0, 'a refused request must not reach the handler'
}

fn test_stop_waits_for_the_inflight_request() {
	state := &ServerState{}
	started := chan bool{}
	released := chan bool{}
	app := slow_app(state, started, released)!
	server := &FakeServer{
		requests: [server_request('GET', '/slow')]
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-started
	stopped := chan bool{}
	spawn stop_async(app, stopped)
	assert wait_until(fn [server] () bool {
		return stdatomic.load_u64(&server.stopped) != 0
	}, 2 * time.second), 'the shutdown must reach the adapter'
	released <- true
	_ := <-stopped
	_ := <-finished
	assert state.hits == 1, 'the shutdown must wait for the in-flight request'
	assert server.responses.len == 1, 'expected one response, got ${server.responses.len}'
	assert server_body_text(server.responses[0]) == 'slow'
}

fn test_stop_times_out_with_a_stuck_request() {
	state := &ServerState{}
	started := chan bool{}
	released := chan bool{}
	app := slow_app(state, started, released)!
	app.configure(shutdown_timeout: 20 * time.millisecond)
	server := &FakeServer{
		requests: [server_request('GET', '/slow')]
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-started
	mut timed_out := false
	app.stop() or { timed_out = err.msg().contains('timed out') }
	assert timed_out, 'a request still running at the deadline must be reported'
	mut second_timed_out := false
	app.stop() or { second_timed_out = err.msg().contains('timed out') }
	assert second_timed_out, 'a repeated stop must report the failed shutdown, not success'
	released <- true
	_ := <-finished
}

fn test_shutdown_lets_the_inflight_request_finish_and_refuses_the_next() {
	state := &ServerState{}
	started := chan bool{}
	released := chan bool{}
	app := slow_app(state, started, released)!
	server := &FakeServer{
		requests: [server_request('GET', '/slow'), server_request('GET', '/users')]
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-started
	stopped := chan bool{}
	spawn stop_async(app, stopped)
	assert wait_until(fn [server] () bool {
		return stdatomic.load_u64(&server.stopped) != 0
	}, 2 * time.second), 'the shutdown must reach the adapter'
	released <- true
	_ := <-stopped
	_ := <-finished
	assert server.responses.len == 1, 'the adapter served a request after shutdown'
	assert server_body_text(server.responses[0]) == 'slow', server_body_text(server.responses[0])
}

// test_stop_passes_the_remaining_deadline_to_the_adapter pins the single budget:
// the adapter is told how much of `shutdown_timeout` is left, not a fresh full
// timeout, so every shutdown step shares one deadline.
fn test_stop_passes_the_remaining_deadline_to_the_adapter() {
	app := server_app(&ServerState{})!
	app.configure(shutdown_timeout: 500 * time.millisecond)
	server := &BlockingServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-server.started
	app.stop()!
	_ := <-finished
	assert server.timeout > 0, 'the adapter must receive a positive remaining timeout'
	assert server.timeout <= 500 * time.millisecond, 'the adapter received ${server.timeout}, above the configured limit'
}

// test_stop_does_not_track_a_direct_serve pins the ownership boundary: a direct
// in-process `serve` is synchronous and owned by its caller, so a shutdown does
// not wait for it. Transport adapters drain the requests they own.
fn test_stop_does_not_track_a_direct_serve() {
	state := &ServerState{}
	started := chan bool{}
	released := chan bool{}
	app := slow_app(state, started, released)!
	app.configure(shutdown_timeout: 500 * time.millisecond)
	served := chan Reply{}
	spawn serve_async(app, server_request('GET', '/slow'), served)
	_ := <-started
	begin := time.sys_mono_now()
	app.stop()!
	elapsed := time.sys_mono_now() - begin
	assert elapsed < u64(100 * time.millisecond), 'stop waited ${elapsed} ns for a direct serve'
	released <- true
	reply := <-served
	assert reply.status == 200, 'expected the direct serve to finish, got ${reply.status}'
	assert server_body_text(reply) == 'slow'
}

fn test_stop_shuts_down_the_adapter_once() {
	app := server_app(&ServerState{})!
	server := &BlockingServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-server.started
	app.stop()!
	app.stop()!
	_ := <-finished
	assert server.shutdowns == 1, 'shutdown must reach the adapter once, got ${server.shutdowns}'
	resp := app.serve(server_request('GET', '/users'))
	assert resp.status == 503, 'expected 503, got ${resp.status}'
}

fn test_run_after_stop_returns_without_starting_the_adapter() {
	app := server_app(&ServerState{})!
	app.stop()!
	server := &BlockingServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	mut returned := false
	select {
		_ := <-finished {
			returned = true
		}
		200 * time.millisecond {
		}
	}
	assert returned, 'run did not return after stop before run'
}

fn test_sigterm_stops_the_server() {
	app := server_app(&ServerState{})!
	server := &BlockingServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-server.started
	C.raise(int(os.Signal.term))
	assert wait_until(fn [server] () bool {
		return stdatomic.load_u64(&server.shutdowns) > 0
	}, 2 * time.second), 'SIGTERM must shut the adapter down'
	_ := <-finished
	resp := app.serve(server_request('GET', '/users'))
	assert resp.status == 503, 'expected 503, got ${resp.status}'
}

// test_run_returns_after_the_shutdown_it_did_not_start pins the wait `run` owes a
// shutdown another goroutine started. The adapter returns as soon as it is told to
// stop, and `run` returning at that moment ends the process while `stop` is still
// closing connections: the drain and the detached handlers are skipped, and under
// `-prealloc` the memory `stop` is still reading is released with the process.
fn test_run_returns_after_the_shutdown_it_did_not_start() {
	state := &ServerState{}
	started := chan bool{}
	released := chan bool{}
	app := slow_app(state, started, released)!
	server := &FakeServer{
		requests: [server_request('GET', '/slow')]
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-started
	stopped := chan bool{}
	spawn stop_async(app, stopped)
	assert wait_until(fn [server] () bool {
		return stdatomic.load_u64(&server.stopped) != 0
	}, 2 * time.second), 'the shutdown must reach the adapter'
	// The adapter is draining the request that is still blocked in its handler.
	mut returned := false
	select {
		returned = <-finished {
		}
		100 * time.millisecond {
		}
	}
	assert !returned, 'run returned while the shutdown it waited for was still draining a request'
	released <- true
	_ := <-stopped
	_ := <-finished
}

fn test_request_stop_from_a_handler_returns_before_the_shutdown() {
	state := &ServerState{}
	app := new(state)
	app.configure(shutdown_timeout: 500 * time.millisecond)
	app.routes(fn [app] (mut r Router) ! {
		r.get('/stop', fn [app] (mut c Ctx) ! {
			app.request_stop()
			c.resp.text('stopping')
		})!
	})!
	server := &BlockingServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn run_async(app, server, finished)
	_ := <-server.started
	started := time.sys_mono_now()
	resp := app.serve(server_request('GET', '/stop'))
	elapsed := time.sys_mono_now() - started
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert server_body_text(resp) == 'stopping', server_body_text(resp)
	assert elapsed < u64(100 * time.millisecond), 'request_stop blocked the handler for ${elapsed} ns'
	assert wait_until(fn [server] () bool {
		return stdatomic.load_u64(&server.shutdowns) > 0
	}, 2 * time.second), 'request_stop must shut the adapter down'
	_ := <-finished
}

fn test_panic_in_a_handler_becomes_500() {
	app := new(&ServerState{})
	app.routes(fn (mut r Router) ! {
		r.get('/boom', fn (mut c Ctx) ! {
			panic('kaboom')
		})!
	})!
	resp := app.serve(server_request('GET', '/boom'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert server_body_text(resp).contains('kaboom'), server_body_text(resp)
	assert resp.content_type != '', 'the panic response must carry a content type'
}

// test_an_error_response_drops_the_headers_the_handler_set pins the replacement
// semantics: a handler that writes a header and then fails must not leak it into
// the rendered error.
fn test_an_error_response_drops_the_headers_the_handler_set() {
	app := new(&ServerState{})
	app.routes(fn (mut r Router) ! {
		r.get('/boom', fn (mut c Ctx) ! {
			c.resp.append_header_custom('X-Leak', '1')!
			return error('kaboom')
		})!
	})!
	resp, headers := serve_with_headers(app, server_request('GET', '/boom'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert header_value(headers, 'X-Leak') == '', 'the error must not carry the handler header'
}

fn test_panic_in_a_middleware_becomes_500() {
	app := new(&ServerState{})
	app.routes(fn (mut r Router) ! {
		r.get('/boom', fn (mut c Ctx) ! {
			c.resp.text('unreachable')
		}, middleware: [panicking_middleware()])!
	})!
	resp := app.serve(server_request('GET', '/boom'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert server_body_text(resp).contains('middleware boom'), server_body_text(resp)
}

fn test_error_handler_renders_every_failure() {
	app := new(&ServerState{})
	app.error_handler(fn (mut c Ctx, err IError) {
		c.resp.status(418)
		c.resp.text('custom: ${err.msg()}')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/gone', fn (mut c Ctx) ! {
			return fail(status: 404, code: 'gone', message: 'the thing is gone')
		})!
		r.get('/boom', fn (mut c Ctx) ! {
			panic('kaboom')
		})!
	})!
	handler_error := app.serve(server_request('GET', '/gone'))
	assert handler_error.status == 418, 'expected 418, got ${handler_error.status}'
	assert server_body_text(handler_error) == 'custom: the thing is gone', server_body_text(handler_error)
	miss := app.serve(server_request('GET', '/nope'))
	assert miss.status == 418, 'expected 418 for a miss, got ${miss.status}'
	panicked := app.serve(server_request('GET', '/boom'))
	assert panicked.status == 418, 'expected 418 for a panic, got ${panicked.status}'
	assert server_body_text(panicked) == 'custom: kaboom', server_body_text(panicked)
}

fn test_on_status_sees_every_response() {
	app := new(&ServerState{})
	app.on_status(fn (mut c Ctx) {
		c.resp.append_header_custom('X-Request-ID', 'abc') or {}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	hit, hit_headers := serve_with_headers(app, server_request('GET', '/users'))
	assert header_value(hit_headers, 'X-Request-ID') == 'abc', header_value(hit_headers,
		'X-Request-ID')
	miss, miss_headers := serve_with_headers(app, server_request('GET', '/nope'))
	assert miss.status == 404, 'expected 404, got ${miss.status}'
	assert header_value(miss_headers, 'X-Request-ID') == 'abc', 'the hook must see a rendered error too'
}

fn test_a_panicking_error_handler_falls_back() {
	app := new(&ServerState{})
	app.error_handler(fn (mut _ Ctx, _ IError) {
		panic('handler boom')
	})
	miss := app.serve(server_request('GET', '/nope'))
	assert miss.status == 404, 'expected 404, got ${miss.status}'
	assert server_body_text(miss).contains('not_found'), server_body_text(miss)
}

fn test_a_panicking_error_handler_leaves_no_partial_response() {
	app := new(&ServerState{})
	app.error_handler(fn (mut c Ctx, _ IError) {
		c.resp.append_header_custom('X-Half', 'written') or {}
		c.resp.status(418)
		panic('handler boom')
	})
	miss, headers := serve_with_headers(app, server_request('GET', '/nope'))
	assert miss.status == 404, 'expected 404, got ${miss.status}'
	assert server_body_text(miss).contains('not_found'), server_body_text(miss)
	assert header_value(headers, 'X-Half') == '', 'the failed hook header must not survive'
}

fn test_the_error_handler_starts_from_a_clean_response() {
	app := new(&ServerState{})
	app.error_handler(fn (mut c Ctx, _ IError) {
		body := if c.resp.body is Text { c.resp.body.value } else { 'non-text' }
		c.resp.text('status=${c.resp.status} headers=${c.resp.headers.len} body=${body.len}')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/gone', fn (mut c Ctx) ! {
			c.resp.append_header_custom('X-Leak', 'handler') or {}
			return fail(status: 404, code: 'gone', message: 'the thing is gone')
		})!
	})!
	resp := app.serve(server_request('GET', '/gone'))
	assert server_body_text(resp) == 'status=404 headers=0 body=0', server_body_text(resp)
}

fn test_a_custom_error_handler_delegates_to_the_built_in_renderer() {
	app := new(&ServerState{})
	app.error_handler(fn (mut c Ctx, err IError) {
		c.render_error(err)
		c.resp.append_header_custom('X-Rendered', 'custom') or {}
	})
	resp, headers := serve_with_headers(app, &RawRequest{
		method:  'GET'.bytes()
		path:    '/nope'.bytes()
		headers: 'Accept: application/problem+json\r\n'.bytes()
	})
	assert resp.status == 404, 'expected 404, got ${resp.status}'
	assert resp.content_type.starts_with('application/problem+json'), resp.content_type
	assert server_body_text(resp).contains('"code":"not_found"'), server_body_text(resp)
	assert header_value(headers, 'X-Rendered') == 'custom', header_value(headers, 'X-Rendered')
}

fn test_a_panicking_on_status_keeps_the_response() {
	app := new(&ServerState{})
	app.on_status(fn (mut _ Ctx) {
		panic('hook boom')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(server_request('GET', '/users'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert server_body_text(resp) == 'ok', server_body_text(resp)
}

fn test_the_dispatcher_negotiates_the_error_body() {
	app := server_app(&ServerState{})!
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    '/nope'.bytes()
		headers: 'Accept: application/problem+json\r\n'.bytes()
	}
	resp := app.serve(raw)
	assert resp.status == 404, 'expected 404, got ${resp.status}'
	assert resp.content_type.starts_with('application/problem+json'), resp.content_type
	assert server_body_text(resp).contains('"code":"not_found"'), server_body_text(resp)
}

fn test_a_hook_reads_the_request_headers() {
	app := new(&ServerState{})
	app.on_status(fn (mut c Ctx) {
		c.resp.append_header_custom('X-Seen', c.req.header(.user_agent)) or {}
	})
	app.error_handler(fn (mut c Ctx, err IError) {
		c.resp.status(err.code())
		c.resp.text('${err.code()} for ${c.req.header(.accept)}')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	hit, hit_headers := serve_with_headers(app, &RawRequest{
		method:  'GET'.bytes()
		path:    '/users'.bytes()
		headers: 'User-Agent: probe\r\n'.bytes()
	})
	assert header_value(hit_headers, 'X-Seen') == 'probe', header_value(hit_headers, 'X-Seen')
	miss := app.serve(&RawRequest{
		method:  'GET'.bytes()
		path:    '/nope'.bytes()
		headers: 'Accept: application/json\r\n'.bytes()
	})
	assert miss.status == 404, 'expected 404, got ${miss.status}'
	assert server_body_text(miss) == '404 for application/json', server_body_text(miss)
}

// MultiFakeServer is a controllable adapter for the multi-listener tests: it
// records prepare/run/shutdown and can fail on run, so the coordination of
// `App.run` is tested without a socket.
struct MultiFakeServer {
mut:
	started   chan bool
	closed    chan bool
	prepared  bool
	fail      bool
	shutdowns u64
}

fn (mut m MultiFakeServer) prepare(_ &App, _ Options) ! {
	m.prepared = true
}

fn (mut m MultiFakeServer) run(_ &App, _ Options) ! {
	m.started <- true
	if m.fail {
		return error('multi fake failed')
	}
	_ := <-m.closed
}

fn (mut m MultiFakeServer) shutdown(_ time.Duration) ! {
	if stdatomic.fetch_add_u64(&m.shutdowns, 1) == 0 {
		m.closed <- true
	}
}

fn test_run_rejects_an_empty_list() {
	mut app := server_app(&ServerState{})!
	app.run() or {
		assert err.msg().contains('at least one'), err.msg()
		return
	}
	assert false, 'an empty server list must be an error'
}

fn test_run_prepares_runs_and_stops_every_adapter() {
	mut app := server_app(&ServerState{})!
	mut one := &MultiFakeServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut two := &MultiFakeServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	done := chan bool{cap: 1}
	spawn fn [mut app, one, two, done] () {
		app.run(one, two) or {}
		done <- true
	}()
	one_started := <-one.started
	two_started := <-two.started
	assert one_started
	assert two_started
	assert one.prepared && two.prepared, 'every adapter must be prepared'
	app.stop()!
	finished := <-done
	assert finished
	assert stdatomic.load_u64(&one.shutdowns) == 1
	assert stdatomic.load_u64(&two.shutdowns) == 1
}

// BarrierState makes two shutdowns prove they ran in parallel: the first waits
// for the second, so a sequential stop would hit the timeout.
struct BarrierState {
mut:
	count u64
}

struct BarrierServer {
mut:
	state     &BarrierState
	started   chan bool
	closed    chan bool
	shutdowns u64
}

fn (mut b BarrierServer) prepare(_ &App, _ Options) ! {}

fn (mut b BarrierServer) run(_ &App, _ Options) ! {
	b.started <- true
	_ := <-b.closed
}

fn (mut b BarrierServer) shutdown(_ time.Duration) ! {
	stdatomic.add_u64(&b.state.count, 1)
	deadline := time.sys_mono_now() + u64(500 * time.millisecond)
	for stdatomic.load_u64(&b.state.count) < 2 {
		if time.sys_mono_now() >= deadline {
			return error('shutdown was not parallel')
		}
		time.sleep(time.millisecond)
	}
	if stdatomic.fetch_add_u64(&b.shutdowns, 1) == 0 {
		b.closed <- true
	}
}

fn test_stop_shuts_down_every_listener_in_parallel() {
	mut app := server_app(&ServerState{})!
	state := &BarrierState{}
	mut one := &BarrierServer{
		state:   state
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut two := &BarrierServer{
		state:   state
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	done := chan bool{cap: 1}
	spawn fn [mut app, one, two, done] () {
		app.run(one, two) or {}
		done <- true
	}()
	one_started := <-one.started
	two_started := <-two.started
	assert one_started
	assert two_started
	app.stop()!
	finished := <-done
	assert finished
	assert stdatomic.load_u64(&one.shutdowns) == 1
	assert stdatomic.load_u64(&two.shutdowns) == 1
}

fn test_run_stops_the_rest_when_one_fails() {
	mut app := server_app(&ServerState{})!
	mut bad := &MultiFakeServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
		fail:    true
	}
	mut good := &MultiFakeServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut failure := ''
	app.run(bad, good) or { failure = err.msg() }
	assert failure.contains('multi fake failed'), failure
	assert stdatomic.load_u64(&good.shutdowns) >= 1, 'the other adapter must be shut down'
}
