module vix

import time

// TestApp is the user's application struct: the state every request shares.
@[heap]
struct TestApp {
	db &TestDB
}

// TestDB stands in for a database handle: the dispatcher test only needs a value
// that survives across requests.
struct TestDB {
mut:
	hits int
}

fn (mut d TestDB) hit() {
	d.hits++
}

// app_fixture returns an app with one route that records a hit and echoes the
// request identity the dispatcher resolved.
fn app_fixture(db &TestDB) !&App {
	app := new(&TestApp{
		db: db
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.app[TestApp]().db.hit()
			c.resp.text('${c.req.method().str()} ${c.req.route()}')
		})!
	})!
	return app
}

// raw_request builds the adapter-side request the dispatcher reads.
fn raw_request(method string, path string) &RawRequest {
	return &RawRequest{
		method: method.bytes()
		path:   path.bytes()
	}
}

// app_body_text returns the text of a text body, or `''` for any other variant.
fn app_body_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn app_ok_handler(mut c Ctx) ! {
	c.resp.text('ok')
}

fn test_dispatch_serves_a_registered_route() {
	db := &TestDB{}
	app := app_fixture(db)!
	resp := app.serve(raw_request('GET', '/users'))
	assert resp.status == 200
	assert app_body_text(resp) == 'GET /users', app_body_text(resp)
	assert db.hits == 1
}

fn test_two_requests_reach_the_same_app_state() {
	db := &TestDB{}
	app := app_fixture(db)!
	app.serve(raw_request('GET', '/users'))
	app.serve(raw_request('GET', '/users'))
	assert db.hits == 2, 'expected 2 hits, got ${db.hits}'
}

fn test_the_app_pointer_reaches_the_handler() {
	state := &TestApp{
		db: &TestDB{}
	}
	app := new(state)
	app.routes(fn [state] (mut r Router) ! {
		r.get('/x', fn [state] (mut c Ctx) ! {
			assert c.app[TestApp]() == state, 'the handler must see the struct passed to new'
			c.resp.text('ok')
		})!
	})!
	assert app.serve(raw_request('GET', '/x')).status == 200
}

// AppLinkRoute is the route-name enum of the dispatcher tests.
enum AppLinkRoute {
	user  @[Path: '/users/{id}']
}

// test_a_handler_builds_a_link_from_the_app_it_captured is the documented way to
// link from a handler: the closure captures the `App` pointer, so the link sees
// every route, including the one registered after the handler.
fn test_a_handler_builds_a_link_from_the_app_it_captured() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn [app] (mut r Router) ! {
		r.get(AppLinkRoute.user, fn [app] (mut c Ctx) ! {
			c.resp.text(app.path_for('later', {})!)
		})!
		r.get('/later', app_ok_handler, name: 'later')!
	})!
	resp := app.serve(raw_request('GET', '/users/7'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert app_body_text(resp) == '/later', app_body_text(resp)
}

// app_link_handler is the factory shape: a named function that returns a handler
// which captured the app, so a route needs no inline closure.
fn app_link_handler(app &App) Handler {
	return fn [app] (mut c Ctx) ! {
		c.resp.text(app.path_for('later', {})!)
	}
}

fn test_a_named_handler_reaches_the_app_through_a_factory() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn [app] (mut r Router) ! {
		r.get(AppLinkRoute.user, app_link_handler(app))!
		r.get('/later', app_ok_handler, name: 'later')!
	})!
	assert app_body_text(app.serve(raw_request('GET', '/users/7'))) == '/later'
}

// app_link_plain is a plain named handler: no closure, no captured app. It reaches
// the router through the context, which is the shape a function in another file
// or a controller method without an `app` field can use.
fn app_link_plain(mut c Ctx) ! {
	c.resp.text(c.path_for('later', {})!)
}

fn test_a_plain_handler_links_through_the_context() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get(AppLinkRoute.user, app_link_plain)!
		r.get('/later', app_ok_handler, name: 'later')!
	})!
	assert app_body_text(app.serve(raw_request('GET', '/users/7'))) == '/later'
}

fn test_a_plain_handler_builds_an_absolute_url() {
	app := new(&TestApp{
		db: &TestDB{}
	}).configure(base_url: 'https://api.example.com')
	app.routes(fn (mut r Router) ! {
		r.get(AppLinkRoute.user, fn (mut c Ctx) ! {
			c.resp.text(c.url_for('later', {})!)
		})!
		r.get('/later', app_ok_handler, name: 'later')!
	})!
	assert app_body_text(app.serve(raw_request('GET', '/users/7'))) == 'https://api.example.com/later'
}

fn test_path_for_on_a_context_without_an_app_is_an_error() {
	c := &Ctx{}
	path := c.path_for('user', {}) or { err.msg() }
	assert path.contains('no app'), path
}

fn test_path_for_on_the_app_needs_no_request() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get(AppLinkRoute.user, app_ok_handler)!
	})!
	assert app.path_for(AppLinkRoute.user, {
		'id': '42'
	})! == '/users/42'
}

fn test_url_for_joins_the_base_url_and_the_path() {
	app := new(&TestApp{
		db: &TestDB{}
	}).configure(base_url: 'https://api.example.com/')
	app.routes(fn (mut r Router) ! {
		r.get(AppLinkRoute.user, app_ok_handler)!
	})!
	assert app.url_for(AppLinkRoute.user, {
		'id': '42'
	})! == 'https://api.example.com/users/42'
}

fn test_url_for_without_a_base_url_is_an_error() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get(AppLinkRoute.user, app_ok_handler)!
	})!
	url := app.url_for(AppLinkRoute.user, {
		'id': '42'
	}) or { err.msg() }
	assert url.contains('base_url'), url
}

fn test_url_for_rejects_a_base_url_that_is_not_an_origin() {
	app := new(&TestApp{
		db: &TestDB{}
	}).configure(base_url: 'api.example.com')
	app.routes(fn (mut r Router) ! {
		r.get(AppLinkRoute.user, app_ok_handler)!
	})!
	url := app.url_for(AppLinkRoute.user, {
		'id': '42'
	}) or { err.msg() }
	assert url.contains('must start with'), url
}

fn test_an_unknown_path_is_a_404() {
	app := app_fixture(&TestDB{})!
	resp := app.serve(raw_request('GET', '/nope'))
	assert resp.status == 404, 'expected 404, got ${resp.status}'
}

fn test_a_wrong_method_is_a_405_with_allow() {
	app := app_fixture(&TestDB{})!
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('POST', '/users'))
	resp := c.resp.snapshot()
	assert resp.status == 405, 'expected 405, got ${resp.status}'
	assert header_value(c.resp.headers, 'Allow') == 'GET, HEAD, OPTIONS', header_value(c.resp.headers,
		'Allow')
}

// test_options_is_answered_with_allow proves the dispatcher answers OPTIONS for a
// path the router knows without a registered handler, so a client can discover
// the methods of a resource.
fn test_options_is_answered_with_allow() {
	app := app_fixture(&TestDB{})!
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('OPTIONS', '/users'))
	resp := c.resp.snapshot()
	assert resp.status == 204, 'expected 204, got ${resp.status}'
	assert header_value(c.resp.headers, 'Allow') == 'GET, HEAD, OPTIONS', header_value(c.resp.headers,
		'Allow')
}

fn test_a_registered_options_route_wins() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.resp.text('get')
		})!
		r.options('/users', fn (mut c Ctx) ! {
			c.resp.text('explicit')
		})!
	})!
	resp := app.serve(raw_request('OPTIONS', '/users'))
	assert resp.status == 200, 'expected the handler to answer, got ${resp.status}'
	assert app_body_text(resp) == 'explicit', app_body_text(resp)
	// The 405 of the same path lists the registered OPTIONS once.
	mut wrong_ctx := Ctx{}
	app.serve_into(mut wrong_ctx, raw_request('POST', '/users'))
	assert header_value(wrong_ctx.resp.headers, 'Allow') == 'GET, HEAD, OPTIONS', header_value(wrong_ctx.resp.headers,
		'Allow')
}

// test_allow_lists_every_method_of_the_path pins the order of a multi-method
// `Allow`: enum order, with OPTIONS last and never twice.
fn test_allow_lists_every_method_of_the_path() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.resp.text('get')
		})!
		r.post('/users', fn (mut c Ctx) ! {
			c.resp.text('post')
		})!
	})!
	mut wrong_ctx := Ctx{}
	app.serve_into(mut wrong_ctx, raw_request('DELETE', '/users'))
	assert header_value(wrong_ctx.resp.headers, 'Allow') == 'GET, POST, HEAD, OPTIONS', header_value(wrong_ctx.resp.headers,
		'Allow')
	mut options_ctx := Ctx{}
	app.serve_into(mut options_ctx, raw_request('OPTIONS', '/users'))
	assert options_ctx.resp.status == 204, 'expected 204, got ${options_ctx.resp.status}'
	assert header_value(options_ctx.resp.headers, 'Allow') == 'GET, POST, HEAD, OPTIONS', header_value(options_ctx.resp.headers,
		'Allow')
}

fn test_options_on_an_unknown_path_is_a_404() {
	app := app_fixture(&TestDB{})!
	resp := app.serve(raw_request('OPTIONS', '/nope'))
	assert resp.status == 404, 'expected 404, got ${resp.status}'
}

fn test_an_unsupported_method_is_rejected_without_a_handler() {
	db := &TestDB{}
	app := app_fixture(db)!
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('TRACE', '/users'))
	resp := c.resp.snapshot()
	assert resp.status == 405, 'expected 405, got ${resp.status}'
	assert header_value(c.resp.headers, 'Allow') == 'GET, HEAD, OPTIONS', 'expected Allow on a 405, got ${header_value(c.resp.headers, 'Allow')}'
	assert db.hits == 0, 'the handler must not run for an unsupported method'
	missing := app.serve(raw_request('TRACE', '/nope'))
	assert missing.status == 404, 'an unknown method on an unknown path must be 404, got ${missing.status}'
}

fn test_a_path_parameter_reaches_the_handler() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users/{id}', fn (mut c Ctx) ! {
			c.resp.text(c.req.param('id'))
		})!
	})!
	resp := app.serve(raw_request('GET', '/users/42'))
	assert app_body_text(resp) == '42', app_body_text(resp)
	// The value is copied raw and decoded on access, so an encoded slash is a
	// parameter value, not a separator.
	decoded := app.serve(raw_request('GET', '/users/a%2Fb'))
	assert app_body_text(decoded) == 'a/b', app_body_text(decoded)
}

// test_a_seeded_context_fills_the_arrays_it_was_given pins the pre-seed contract
// documented on `Ctx`: the dispatcher and the header accessor append into the
// arrays the caller handed over, so an adapter that keeps them allocates no
// request slice per request.
fn test_a_seeded_context_fills_the_arrays_it_was_given() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users/{id}/posts/{post}', fn (mut c Ctx) ! {
			headers := c.req.headers()
			c.req.set[TestDB]('test.db', &TestDB{})
			c.resp.text('${c.req.param('id')}/${c.req.param('post')}/${headers.len}')
		})!
	})!
	params_buf := []ParamKV{cap: 2}
	headers_buf := []HeaderKV{cap: 2}
	state_buf := []StateKV{cap: 1}
	mut c := Ctx{}
	c.req.params = params_buf
	c.req.headers = headers_buf
	c.req.state = state_buf
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    '/users/42/posts/7'.bytes()
		headers: 'Accept: text/plain\r\nHost: example.com\r\n'.bytes()
	}
	for _ in 0 .. 2 {
		app.serve_into(mut c, raw)
		assert app_body_text(c.resp.snapshot()) == '42/7/2'
		assert c.req.params.len == 2
		assert c.req.headers.len == 2
		assert c.req.state.len == 1
		assert c.req.params.data == params_buf.data
		assert c.req.headers.data == headers_buf.data
		assert c.req.state.data == state_buf.data
	}
}

fn test_a_handler_error_is_rendered() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/fail', fn (mut c Ctx) ! {
			return fail(status: 418, code: 'teapot', message: 'short and stout')
		})!
	})!
	resp := app.serve(raw_request('GET', '/fail'))
	assert resp.status == 418, 'expected 418, got ${resp.status}'
}

fn test_routes_reports_a_registration_error() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
		r.get('/x', app_ok_handler)!
	}) or {
		assert err.msg().contains('already has a GET handler'), err.msg()
		return
	}
	assert false, 'a duplicate route must be reported by routes'
}

fn test_new_sets_the_keepalive_anchor() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	// The anchor is what keeps the user's struct reachable once the caller holds
	// only the App; the collector itself cannot be observed from here, because it
	// scans the `App.user_state_ptr` pointer conservatively.
	assert !isnil(app.keepalive), 'new must anchor the user app'
}

// AppRecorder keeps the path of every request the global middleware saw, so a test
// proves a request that matches no route still enters the chain.
struct AppRecorder {
mut:
	paths []string
}

fn (mut r AppRecorder) record(path string) {
	r.paths << path
}

fn app_recording_middleware(rec &AppRecorder) Middleware {
	return middleware(fn [rec] (next Handler) Handler {
		return fn [rec, next] (mut c Ctx) ! {
			rec.record(c.req.path())
			next(mut c)!
		}
	})
}

fn app_with_recorder(rec &AppRecorder) !&App {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.use(app_recording_middleware(rec))
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	return app
}

fn test_a_global_middleware_sees_a_404() {
	rec := &AppRecorder{}
	app := app_with_recorder(rec)!
	resp := app.serve(raw_request('GET', '/missing'))
	assert resp.status == 404, 'expected 404, got ${resp.status}'
	assert rec.paths == ['/missing'], 'expected the 404 in the chain, got ${rec.paths}'
}

fn test_a_global_middleware_sees_a_405() {
	rec := &AppRecorder{}
	app := app_with_recorder(rec)!
	resp := app.serve(raw_request('POST', '/x'))
	assert resp.status == 405, 'expected 405, got ${resp.status}'
	assert rec.paths == ['/x'], 'expected the 405 in the chain, got ${rec.paths}'
}

fn test_a_global_middleware_sees_an_unknown_method() {
	rec := &AppRecorder{}
	app := app_with_recorder(rec)!
	resp := app.serve(raw_request('TRACE', '/x'))
	assert resp.status == 405, 'expected 405, got ${resp.status}'
	assert rec.paths == ['/x'], 'expected the unknown method in the chain, got ${rec.paths}'
}

fn test_a_global_middleware_sees_the_automatic_options() {
	rec := &AppRecorder{}
	app := app_with_recorder(rec)!
	resp := app.serve(raw_request('OPTIONS', '/x'))
	assert resp.status == 204, 'expected 204, got ${resp.status}'
	assert rec.paths == ['/x'], 'expected the OPTIONS in the chain, got ${rec.paths}'
}

fn test_a_global_middleware_sees_a_limit_rejection() {
	rec := &AppRecorder{}
	app := app_with_recorder(rec)!
	app.configure(
		limits: Limits{
			max_body_size: 4
		}
	)
	mut raw := raw_request('POST', '/x')
	raw.source = Buffered{
		data: []u8{len: 8}
	}
	resp := app.serve(raw)
	assert resp.status == 413, 'expected 413, got ${resp.status}'
	assert rec.paths == ['/x'], 'expected the 413 in the chain, got ${rec.paths}'
}

fn test_a_global_middleware_sees_a_shutdown_refusal() {
	rec := &AppRecorder{}
	app := app_with_recorder(rec)!
	app.stop()!
	resp := app.serve(raw_request('GET', '/x'))
	assert resp.status == 503, 'expected 503, got ${resp.status}'
	assert rec.paths == ['/x'], 'expected the 503 in the chain, got ${rec.paths}'
}

// AppPanicLog counts the panics a user recover middleware caught.
struct AppPanicLog {
mut:
	count int
}

fn (mut p AppPanicLog) hit() {
	p.count++
}

fn app_recover_middleware(log &AppPanicLog) Middleware {
	return middleware(fn [log] (next Handler) Handler {
		return fn [log, next] (mut c Ctx) ! {
			defer {
				if msg := recover() {
					log.hit()
					c.render_error(fail(
						status:  500
						code:    'internal'
						message: msg
					))
				}
			}
			next(mut c)!
		}
	})
}

fn test_a_global_recover_middleware_sees_a_chain_panic() {
	log := &AppPanicLog{}
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.use(app_recover_middleware(log))
	app.routes(fn (mut r Router) ! {
		r.get('/panic', fn (mut _ Ctx) ! {
			panic('boom from the route chain')
		})!
	})!
	resp := app.serve(raw_request('GET', '/panic'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert log.count == 1, 'expected the middleware to catch the panic, got ${log.count}'
}

fn test_the_default_frame_still_answers_a_panic() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/panic', fn (mut _ Ctx) ! {
			panic('boom without a recover middleware')
		})!
	})!
	resp := app.serve(raw_request('GET', '/panic'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
}

fn test_use_after_a_route_reaches_that_route() {
	rec := &AppRecorder{}
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	app.use(app_recording_middleware(rec))
	assert app.serve(raw_request('GET', '/x')).status == 200
	assert rec.paths == ['/x'], 'expected a later use to wrap the route, got ${rec.paths}'
}

// AppComposeCounter counts how often a middleware factory ran, which is how many
// times the chain was composed.
struct AppComposeCounter {
mut:
	count int
}

fn (mut c AppComposeCounter) inc() {
	c.count++
}

fn app_counting_middleware(counter &AppComposeCounter) Middleware {
	counter.inc()
	return middleware(fn (next Handler) Handler {
		return next
	})
}

fn test_the_global_chain_is_composed_once() {
	counter := &AppComposeCounter{}
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.use(app_counting_middleware(counter))
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	assert counter.count == 1, 'expected one composition, got ${counter.count}'
	for _ in 0 .. 100 {
		app.serve(raw_request('GET', '/x'))
	}
	assert counter.count == 1, 'the chain must be composed once, got ${counter.count}'
}

// AppFactoryProbe records what a middleware factory received at registration.
struct AppFactoryProbe {
mut:
	calls   int
	matched bool
}

fn test_a_middleware_factory_receives_the_app_at_registration() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	mut probe := &AppFactoryProbe{}
	app.use(fn [mut probe, app] (got &App) Layer {
		probe.calls++
		probe.matched = got == app
		return fn (next Handler) Handler {
			return next
		}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	assert probe.calls == 1, 'expected one factory call, got ${probe.calls}'
	assert probe.matched, 'the factory must receive the application it is installed on'
	assert app.serve(raw_request('GET', '/x')).status == 200
	assert probe.calls == 1, 'requests must not call the factory again, got ${probe.calls}'
}

fn test_a_group_middleware_factory_receives_the_app_at_registration() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	mut probe := &AppFactoryProbe{}
	app.routes(fn [mut probe, app] (mut r Router) ! {
		r.group('/api', fn [mut probe, app] (mut g Group) ! {
			g.use(fn [mut probe, app] (got &App) Layer {
				probe.calls++
				probe.matched = got == app
				return fn (next Handler) Handler {
					return next
				}
			})
			g.get('/x', app_ok_handler)!
		})!
	})!
	assert probe.calls == 1, 'expected one factory call, got ${probe.calls}'
	assert probe.matched, 'the group factory must receive the owning application'
	assert app.serve(raw_request('GET', '/api/x')).status == 200
	assert probe.calls == 1, 'requests must not call the factory again, got ${probe.calls}'
}

fn test_later_app_use_does_not_recall_earlier_factories() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	mut first := &AppFactoryProbe{}
	mut second := &AppFactoryProbe{}
	app.use(fn [mut first, app] (got &App) Layer {
		first.calls++
		first.matched = got == app
		return fn (next Handler) Handler {
			return next
		}
	})
	app.use(fn [mut second, app] (got &App) Layer {
		second.calls++
		second.matched = got == app
		return fn (next Handler) Handler {
			return next
		}
	})
	assert first.calls == 1, 'expected the first factory once, got ${first.calls}'
	assert second.calls == 1, 'expected the second factory once, got ${second.calls}'
	assert first.matched && second.matched, 'both factories must receive the application'
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	assert app.serve(raw_request('GET', '/x')).status == 200
	assert first.calls == 1, 'the first factory must not rerun on a later use, got ${first.calls}'
	assert second.calls == 1, 'requests must not call the second factory, got ${second.calls}'
}

fn test_a_pipeline_middleware_factory_receives_the_app_at_registration() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	mut probe := &AppFactoryProbe{}
	app.routes(fn [mut probe, app] (mut r Router) ! {
		r.pipeline('api', [fn [mut probe, app] (got &App) Layer {
			probe.calls++
			probe.matched = got == app
			return fn (next Handler) Handler {
				return next
			}
		}])!
		r.group('/api', fn (mut g Group) ! {
			g.pipe('api')!
			g.get('/x', app_ok_handler)!
		})!
	})!
	assert probe.calls == 1, 'expected one pipeline factory call, got ${probe.calls}'
	assert probe.matched, 'the pipeline factory must receive the owning application'
	assert app.serve(raw_request('GET', '/api/x')).status == 200
	assert probe.calls == 1, 'requests must not call the pipeline factory again, got ${probe.calls}'
}

fn test_a_route_middleware_factory_receives_the_app_at_registration() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	mut probe := &AppFactoryProbe{}
	app.routes(fn [mut probe, app] (mut r Router) ! {
		r.get('/x', app_ok_handler,
			middleware: [fn [mut probe, app] (got &App) Layer {
				probe.calls++
				probe.matched = got == app
				return fn (next Handler) Handler {
					return next
				}
			}]
		)!
	})!
	assert probe.calls == 1, 'expected one route factory call, got ${probe.calls}'
	assert probe.matched, 'the route factory must receive the owning application'
	assert app.serve(raw_request('GET', '/x')).status == 200
	assert probe.calls == 1, 'requests must not call the route factory again, got ${probe.calls}'
}

// AppSetupBuf is the scratch a global middleware reads, to prove the store is
// entered before the user chain.
struct AppSetupBuf {
mut:
	touched int
}

fn (mut b AppSetupBuf) reset() {
	b.touched = 0
}

fn app_setup_middleware(key ScratchKey) Middleware {
	return middleware(fn [key] (next Handler) Handler {
		return fn [key, next] (mut c Ctx) ! {
			assert c.req.remaining() > 0, 'the deadline must be set before the middleware'
			mut buf := c.scratch[AppSetupBuf](key)
			buf.touched++
			next(mut c)!
		}
	})
}

fn test_a_global_middleware_sees_the_deadline_and_the_scratch() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	// The deadline is opt-in, so the test sets one to see it.
	app.configure(
		limits: Limits{
			request_timeout: 30 * time.second
		}
	)
	key := app.scratch[AppSetupBuf](
		factory: fn () Resettable {
			return &AppSetupBuf{}
		}
	)
	app.use(app_setup_middleware(key))
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	resp := app.serve(raw_request('GET', '/x'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
}

fn app_short_circuit_middleware() Middleware {
	return middleware(fn (next Handler) Handler {
		return fn (mut c Ctx) ! {
			c.resp.text('short')
		}
	})
}

fn test_a_short_circuit_answers_before_the_route() {
	state := &TestApp{
		db: &TestDB{}
	}
	app := new(state)
	app.use(app_short_circuit_middleware())
	app.routes(fn (mut r Router) ! {
		r.get('/x', fn (mut c Ctx) ! {
			c.app[TestApp]().db.hit()
			c.resp.text('route')
		})!
	})!
	resp := app.serve(raw_request('GET', '/x'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert app_body_text(resp) == 'short', 'expected the short-circuit body, got ${app_body_text(resp)}'
	assert state.db.hits == 0, 'the short-circuit must not reach the route'
}

fn test_a_405_carries_allow_without_committing_the_block() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.use(middleware(fn (next Handler) Handler {
		return fn [next] (mut c Ctx) ! {
			c.resp.append_header_custom('X-Mw', '1') or {}
			next(mut c)!
		}
	}))
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('POST', '/x'))
	assert c.resp.status == 405, 'expected 405, got ${c.resp.status}'
	assert c.resp.header(.allow) == 'GET, HEAD, OPTIONS', 'expected Allow, got ${c.resp.header(.allow)}'
	assert c.resp.header_custom('X-Mw') == '', 'an uncommitted middleware header must not survive a 405'
}

struct AppErrorBufferCheck {
mut:
	clean bool
}

fn (mut c AppErrorBufferCheck) record(clean bool) {
	c.clean = clean
}

fn test_error_handler_starts_with_a_clean_body_buffer() {
	check := &AppErrorBufferCheck{}
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.error_handler(fn [check] (mut c Ctx, _ IError) {
		check.record(c.resp.body_buf.len == 0)
		c.resp.text('custom')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/bytes-then-fail', fn (mut c Ctx) ! {
			c.resp.bytes(fn (mut out []u8) ! {
				out << 'stale'.bytes()
			})!
			return fail(status: 500, code: 'internal', message: 'boom')
		})!
	})!
	resp := app.serve(raw_request('GET', '/bytes-then-fail'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert check.clean, 'the error handler must not see the failed handler body buffer'
}

fn test_on_status_restores_a_borrowed_body_after_a_panic() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.post('/view', fn (mut c Ctx) ! {
			body := c.req.body_bytes()!
			c.resp.bytes_view(body)
		})!
	})!
	app.on_status(fn (mut c Ctx) {
		c.resp.text('changed')
		panic('hook boom')
	})
	mut c := Ctx{}
	raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/view'.bytes()
		source: Buffered{
			data: 'borrowed'.bytes()
		}
	}
	app.serve_into(mut c, raw)
	match c.resp.body {
		BytesView {
			assert c.resp.body.bytes() == 'borrowed'.bytes()
		}
		else {
			assert false
		}
	}
}

fn test_on_status_restores_the_content_type_flag_after_a_panic() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/ok', fn (mut c Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	app.on_status(fn (mut c Ctx) {
		c.resp.append_header(.content_type, 'application/custom') or {}
		panic('hook boom')
	})
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('GET', '/ok'))
	assert !c.resp.content_type_is_set(), 'the panicking hook left the content type flag set'
	assert c.resp.content_type == content_type_text, c.resp.content_type
}

// AppStatusLog records the order in which the `on_status` hooks ran.
struct AppStatusLog {
mut:
	order []string
}

fn (mut l AppStatusLog) add(name string) {
	l.order << name
}

fn test_on_status_hooks_run_in_registration_order() {
	log := &AppStatusLog{}
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.on_status(fn [log] (mut _ Ctx) {
		log.add('first')
	})
	app.on_status(fn [log] (mut _ Ctx) {
		log.add('second')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/x', app_ok_handler)!
	})!
	assert app.serve(raw_request('GET', '/x')).status == 200
	assert log.order == ['first', 'second'], 'expected both hooks in order, got ${log.order}'
}

// AppPanicReport records the message and the path an `on_panic` hook saw.
struct AppPanicReport {
mut:
	msg  string
	path string
}

fn (mut r AppPanicReport) record(path string, msg string) {
	r.msg = msg
	r.path = path
}

fn test_on_panic_sees_the_message_and_the_request() {
	report := &AppPanicReport{}
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.on_panic(fn [report] (mut c Ctx, msg string) {
		report.record(c.req.path(), msg)
	})
	app.routes(fn (mut r Router) ! {
		r.get('/panic', fn (mut _ Ctx) ! {
			panic('boom from the on_panic test')
		})!
	})!
	resp := app.serve(raw_request('GET', '/panic'))
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert report.msg == 'boom from the on_panic test', 'expected the message, got "${report.msg}"'
	assert report.path == '/panic', 'expected the path, got "${report.path}"'
}

// app_panics reports whether `f` panicked. `recover()` must be called directly in
// a defer block, and a function that recovers returns the zero value of its result
// type, so the answer travels through a pointer.
fn app_panics(out &bool, f fn ()) {
	defer {
		if _ := recover() {
			unsafe {
				*out = true
			}
		}
	}
	f()
}

fn test_registration_after_run_is_refused() {
	mut app := new(&TestApp{
		db: &TestDB{}
	})
	app.serving = 1
	mut used := false
	app_panics(&used, fn [app] () {
		app.use(middleware(fn (next Handler) Handler {
			return next
		}))
	})
	assert used, 'App.use while the server is running must panic'
	mut configured := false
	app_panics(&configured, fn [app] () {
		app.configure(Options{ workers: 1 })
	})
	assert configured, 'App.configure while the server is running must panic'
}

// wait_for_job returns true when `ch` yields within a second, so a test fails instead
// of hanging when a job never runs.
fn wait_for_job(ch chan int) bool {
	for _ in 0 .. 1000 {
		mut v := 0
		if ch.try_pop(mut v) == .success {
			return true
		}
		time.sleep(1 * time.millisecond)
	}
	return false
}

fn test_pool_runs_a_job_and_stop_closes_it() {
	mut app := new(&TestApp{
		db: &TestDB{}
	})
	workers := app.pool(workers: 1)!
	done := chan int{cap: 1}
	workers.submit(fn [done] () ! {
		done <- 1
	})!
	assert wait_for_job(done), 'the job never ran'
	app.stop()!
	workers.submit(fn () ! {}) or {
		assert err.msg().contains('closed'), err.msg()
		return
	}
	assert false, 'a submit after stop must be an error'
}

fn app_stop_async(app &App, done chan bool) {
	app.stop() or {}
	done <- true
}

fn test_concurrent_stop_waits_for_the_pool_job() {
	mut app := new(&TestApp{
		db: &TestDB{}
	})
	app.configure(shutdown_timeout: 2 * time.second)
	workers := app.pool(workers: 1)!
	started := chan bool{}
	release := chan bool{}
	workers.submit(fn [started, release] () ! {
		started <- true
		_ := <-release
	})!
	_ := <-started
	first_done := chan bool{cap: 1}
	spawn app_stop_async(app, first_done)
	deadline := time.sys_mono_now() + u64(2 * time.second)
	for !isnil(app.worker_pool) && time.sys_mono_now() < deadline {
		time.sleep(1 * time.millisecond)
	}
	if !isnil(app.worker_pool) {
		release <- true
		_ := <-first_done
		assert false, 'the first stop never reached the pool'
	}
	second_done := chan bool{cap: 1}
	spawn app_stop_async(app, second_done)
	mut second_returned := false
	select {
		_ := <-second_done {
			second_returned = true
		}
		100 * time.millisecond {
		}
	}
	release <- true
	_ := <-first_done
	_ := <-second_done
	assert !second_returned, 'the second stop returned while the pool job was still running'
}

fn test_a_second_pool_is_an_error() {
	mut app := new(&TestApp{
		db: &TestDB{}
	})
	app.pool(workers: 1)!
	app.pool(workers: 1) or {
		assert err.msg().contains('one pool'), err.msg()
		app.stop() or {}
		return
	}
	assert false, 'a second pool must be an error'
}

fn test_head_uses_the_get_route_by_default() {
	db := &TestDB{}
	app := app_fixture(db)!
	resp := app.serve(raw_request('HEAD', '/users'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert db.hits == 1, 'expected the GET handler to run once, got ${db.hits}'
}

fn test_head_to_get_can_be_disabled() {
	db := &TestDB{}
	app := app_fixture(db)!
	app.configure(Options{
		head_to_get: false
	})
	mut head_ctx := Ctx{}
	app.serve_into(mut head_ctx, raw_request('HEAD', '/users'))
	assert head_ctx.resp.status == 405, 'expected 405, got ${head_ctx.resp.status}'
	assert head_ctx.resp.header(.allow) == 'GET, OPTIONS', 'expected no implicit HEAD, got "${head_ctx.resp.header(.allow)}"'
	assert db.hits == 0, 'the GET handler must not run with the fallback disabled'
	mut post_ctx := Ctx{}
	app.serve_into(mut post_ctx, raw_request('POST', '/users'))
	assert post_ctx.resp.header(.allow) == 'GET, OPTIONS', 'expected no implicit HEAD, got "${post_ctx.resp.header(.allow)}"'
}

fn test_an_explicit_head_route_wins_over_the_get_fallback() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/x', fn (mut c Ctx) ! {
			c.resp.text('get')
		})!
		r.head('/x', fn (mut c Ctx) ! {
			c.resp.text('head')
		})!
	})!
	resp := app.serve(raw_request('HEAD', '/x'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert app_body_text(resp) == 'head', 'expected the explicit HEAD route, got "${app_body_text(resp)}"'
}

fn test_head_falls_back_to_a_parameterized_get_route() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/items/{id}', fn (mut c Ctx) ! {
			c.resp.text(c.req.param('id'))
		})!
	})!
	resp := app.serve(raw_request('HEAD', '/items/42'))
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert app_body_text(resp) == '42', 'expected the parameter from the GET route, got "${app_body_text(resp)}"'
}

fn test_head_on_a_post_only_path_is_a_405_without_head() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.post('/submit', app_ok_handler)!
	})!
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('HEAD', '/submit'))
	assert c.resp.status == 405, 'expected 405, got ${c.resp.status}'
	assert c.resp.header(.allow) == 'POST, OPTIONS', 'expected no implicit HEAD, got "${c.resp.header(.allow)}"'
}
