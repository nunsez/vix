module vix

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
			c.text('${c.method().str()} ${c.route()}')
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
fn app_body_text(r Response) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn app_ok_handler(mut c Ctx) ! {
	c.text('ok')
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
			c.text('ok')
		})!
	})!
	assert app.serve(raw_request('GET', '/x')).status == 200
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
	resp := c.snapshot()
	assert resp.status == 405, 'expected 405, got ${resp.status}'
	assert header_value(c.resp_headers, 'Allow') == 'GET, OPTIONS', header_value(c.resp_headers,
		'Allow')
}

// test_options_is_answered_with_allow proves the dispatcher answers OPTIONS for a
// path the router knows without a registered handler, so a client can discover
// the methods of a resource.
fn test_options_is_answered_with_allow() {
	app := app_fixture(&TestDB{})!
	mut c := Ctx{}
	app.serve_into(mut c, raw_request('OPTIONS', '/users'))
	resp := c.snapshot()
	assert resp.status == 204, 'expected 204, got ${resp.status}'
	assert header_value(c.resp_headers, 'Allow') == 'GET, OPTIONS', header_value(c.resp_headers,
		'Allow')
}

fn test_a_registered_options_route_wins() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users', fn (mut c Ctx) ! {
			c.text('get')
		})!
		r.options('/users', fn (mut c Ctx) ! {
			c.text('explicit')
		})!
	})!
	resp := app.serve(raw_request('OPTIONS', '/users'))
	assert resp.status == 200, 'expected the handler to answer, got ${resp.status}'
	assert app_body_text(resp) == 'explicit', app_body_text(resp)
	// The 405 of the same path lists the registered OPTIONS once.
	mut wrong_ctx := Ctx{}
	app.serve_into(mut wrong_ctx, raw_request('POST', '/users'))
	assert header_value(wrong_ctx.resp_headers, 'Allow') == 'GET, OPTIONS', header_value(wrong_ctx.resp_headers,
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
			c.text('get')
		})!
		r.post('/users', fn (mut c Ctx) ! {
			c.text('post')
		})!
	})!
	mut wrong_ctx := Ctx{}
	app.serve_into(mut wrong_ctx, raw_request('DELETE', '/users'))
	assert header_value(wrong_ctx.resp_headers, 'Allow') == 'GET, POST, OPTIONS', header_value(wrong_ctx.resp_headers,
		'Allow')
	mut options_ctx := Ctx{}
	app.serve_into(mut options_ctx, raw_request('OPTIONS', '/users'))
	assert options_ctx.status == 204, 'expected 204, got ${options_ctx.status}'
	assert header_value(options_ctx.resp_headers, 'Allow') == 'GET, POST, OPTIONS', header_value(options_ctx.resp_headers,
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
	resp := app.serve(raw_request('TRACE', '/users'))
	assert resp.status == 405, 'expected 405, got ${resp.status}'
	assert db.hits == 0, 'the handler must not run for an unsupported method'
}

fn test_a_path_parameter_reaches_the_handler() {
	app := new(&TestApp{
		db: &TestDB{}
	})
	app.routes(fn (mut r Router) ! {
		r.get('/users/{id}', fn (mut c Ctx) ! {
			c.text(c.param('id'))
		})!
	})!
	resp := app.serve(raw_request('GET', '/users/42'))
	assert app_body_text(resp) == '42', app_body_text(resp)
	// The value is copied raw and decoded on access, so an encoded slash is a
	// parameter value, not a separator.
	decoded := app.serve(raw_request('GET', '/users/a%2Fb'))
	assert app_body_text(decoded) == 'a/b', app_body_text(decoded)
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
	// scans the `app_raw` pointer conservatively.
	assert !isnil(app.keepalive), 'new must anchor the user app'
}
