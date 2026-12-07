module vix

import os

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
	requests  []&RawRequest
	responses []Response
	opts      Options
	stopped   bool
}

fn (mut f FakeServer) run(app &App, opts Options) ! {
	f.opts = opts
	for raw in f.requests {
		f.responses << app.serve(raw)
	}
}

fn (mut f FakeServer) shutdown() ! {
	f.stopped = true
}

// server_app returns an app with one route that records a hit and echoes the
// request identity the dispatcher resolved.
fn server_app(state &ServerState) !&App {
	app := new(state)
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) !Response {
			c.app[ServerState]().hit()
			return text('${c.method().str()} ${c.route()}')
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

// server_body_text returns the text of a text body, or `''` for any other
// variant.
fn server_body_text(r Response) string {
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
