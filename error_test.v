module vix

// response_text returns the text of a response body. Test files are separate
// binaries, so a helper cannot be shared with response_test.v.
fn response_text(r Reply) string {
	return if r.body is Text { r.body.value } else { '' }
}

// reply_content_type returns the default content type of a response, or `''` when it
// has none. A header the handler set through `Ctx` is not part of the value.
fn reply_content_type(r Reply) string {
	return r.content_type
}

fn test_fail_fills_kind_from_status() {
	e := fail(status: 404, code: 'not_found', message: 'user 7 does not exist')
	assert e.status == 404
	assert e.code == 'not_found'
	assert e.kind == 'client'
	assert e.message == 'user 7 does not exist'
	assert fail(status: 503, code: 'unavailable', message: 'down').kind == 'server'
}

fn test_fail_defaults_status_to_500() {
	e := fail(code: 'internal', message: 'boom')
	assert e.status == 500, 'expected 500, got ${e.status}'
	assert e.kind == 'server'
}

fn test_http_error_is_ierror() {
	boom() or {
		assert err.msg() == 'user 7 does not exist'
		assert err.code() == 404
		if err is HttpError {
			assert err.status == 404
			assert err.code == 'not_found'
		} else {
			assert false, 'expected HttpError, got ${typeof(err).name}'
		}
		return
	}
	assert false, 'boom() must fail'
}

// boom returns an HttpError through a `!` signature, which is the only way to
// prove the struct satisfies IError without embedding Error.
fn boom() !int {
	return fail(status: 404, code: 'not_found', message: 'user 7 does not exist')
}

struct RenderCase {
	input    string
	expected string
}

const render_cases = [
	RenderCase{
		input:    'application/json'
		expected: content_type_problem
	},
	RenderCase{
		input:    'application/problem+json'
		expected: content_type_problem
	},
	RenderCase{
		input:    'text/html,application/xhtml+xml,*/*;q=0.8'
		expected: content_type_html
	},
	RenderCase{
		input:    'text/plain'
		expected: content_type_text
	},
	RenderCase{
		input:    '*/*'
		expected: content_type_text
	},
	RenderCase{
		input:    ''
		expected: content_type_text
	},
	RenderCase{
		input:    'application/json;q=0.9,text/html;q=0.1'
		expected: content_type_html
	},
	RenderCase{
		input:    'TEXT/HTML'
		expected: content_type_html
	},
	RenderCase{
		input:    'application/xhtml+xml'
		expected: content_type_text
	},
	RenderCase{
		input:    'text/html;q=0'
		expected: content_type_html
	},
]

@[assert_continues]
fn test_render_negotiates_on_accept() {
	for case in render_cases {
		r := render(fail(status: 404, code: 'not_found', message: 'gone'),
			accept: case.input
			env:    .dev
		)
		assert reply_content_type(r) == case.expected, '${case.input}: expected ${case.expected}, got ${reply_content_type(r)}'
		assert r.status == 404, '${case.input}: expected 404, got ${r.status}'
	}
}

fn test_render_problem_body_in_dev() {
	// dev and prod differ only in the message; the rest of the body is pinned.
	r := render(fail(status: 404, code: 'not_found', message: 'user 7 does not exist'),
		accept: 'application/json'
		env:    .dev
	)
	assert response_text(r) == '{"status":404,"code":"not_found","kind":"client","message":"user 7 does not exist"}'
}

fn test_render_problem_body_in_prod_hides_message() {
	r := render(fail(status: 404, code: 'not_found', message: 'user 7 does not exist'),
		accept: 'application/json'
		env:    .prod
	)
	assert response_text(r) == '{"status":404,"code":"not_found","kind":"client"}'
}

fn test_render_problem_body_carries_field_errors() {
	r := render(fail(
		status:  422
		code:    'validation_failed'
		message: 'name is required'
		fields:  [
			FieldError{
				field:   'name'
				code:    'required'
				message: 'is required'
			},
		]
	), accept: 'application/json', env: .prod)
	assert response_text(r) == '{"status":422,"code":"validation_failed","kind":"client","fields":[{"field":"name","code":"required","message":"is required"}]}'
}

fn test_render_text_body() {
	dev := render(fail(status: 404, code: 'not_found', message: 'gone'), accept: '*/*', env: .dev)
	assert response_text(dev) == '404 not_found: gone'
	prod := render(fail(status: 404, code: 'not_found', message: 'gone'), accept: '*/*', env: .prod)
	assert response_text(prod) == '404 not_found'
}

fn test_render_html_escapes_message() {
	r := render(fail(status: 400, code: 'bad_request', message: '<script>alert(1)</script>'),
		accept: 'text/html'
		env:    .dev
	)
	value := response_text(r)
	assert value.contains('400 bad_request')
	assert value.contains('&lt;script&gt;alert(1)&lt;/script&gt;')
	assert !value.contains('<script>')
}

fn test_render_html_in_prod_hides_message() {
	r := render(fail(status: 500, code: 'internal', message: 'secret detail'),
		accept: 'text/html'
		env:    .prod
	)
	value := response_text(r)
	assert !value.contains('secret detail')
	assert value.contains('500 internal')
}

fn test_render_unknown_error_becomes_500() {
	r := render(error('boom'), accept: 'application/json', env: .dev)
	assert r.status == 500
	assert response_text(r) == '{"status":500,"code":"internal","kind":"server","message":"boom"}'
	prod := render(error('boom'), accept: 'application/json', env: .prod)
	assert prod.status == 500
	assert !response_text(prod).contains('boom')
}

fn test_render_error_clears_the_reusable_body_buffer() {
	mut c := Ctx{}
	c.resp.bytes(fn (mut out []u8) ! {
		out << 'stale bytes'.bytes()
	})!
	assert c.resp.body_buf.len == 11
	c.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	assert c.resp.body_buf.len == 0, 'an error render must clear the stale body buffer'
}

fn test_render_error_writes_the_context() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-Stale', 'from the chain') or {}
	c.render_error(fail(status: 404, code: 'not_found', message: 'gone'))
	assert c.resp.status == 404, 'expected 404, got ${c.resp.status}'
	assert c.resp.content_type == content_type_text, c.resp.content_type
	assert c.resp.headers.len == 0, 'the rendered error must replace the chain headers'
	assert response_text(c.resp.snapshot()) == '404 not_found: gone', response_text(c.resp.snapshot())
}

fn test_render_error_keeps_a_committed_header() {
	mut c := Ctx{}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	c.resp.append_header_custom('X-Stale', 'from the chain') or {}
	c.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	assert c.resp.header_custom('X-Request-Id') == 'id-1', 'expected the committed id, got "${c.resp.header_custom('X-Request-Id')}"'
	assert c.resp.header_custom('X-Stale') == '', 'expected the failed handler header to be dropped'
}

fn test_render_error_keeps_the_headers_written_before_a_commit() {
	mut c := Ctx{}
	c.resp.append_header_custom('X-A', '1') or {}
	c.resp.commit()
	c.resp.append_header_custom('X-B', '2') or {}
	c.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	assert c.resp.header_custom('X-A') == '1', 'expected the header written before the commit'
	assert c.resp.header_custom('X-B') == '', 'expected the header written after the commit to be dropped'
}

fn test_render_error_keeps_the_commit_through_a_header_rewrite() {
	// `delete_header` and `set_header` rebuild the block, so the mark has to move
	// with the lines that were inside it.
	mut c := Ctx{}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	c.resp.append_header_custom('X-Drop', 'gone') or {}
	c.resp.delete_header_custom('X-Drop')
	c.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	assert c.resp.header_custom('X-Request-Id') == 'id-1', 'expected the id to survive a delete'
	assert c.resp.header_custom('X-Drop') == '', 'expected the deleted header to stay gone'

	mut d := Ctx{}
	d.resp.keep_header_custom('X-Request-Id', 'id-2') or {}
	d.resp.set_header_custom('X-Mode', 'fast') or {}
	d.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	assert d.resp.header_custom('X-Request-Id') == 'id-2', 'expected the id to survive a replace'
	assert d.resp.header_custom('X-Mode') == '', 'expected the handler header to be dropped'
}

fn test_render_error_keeps_a_replaced_committed_header() {
	// Replacing a committed header rewrites the block, so the mark has to move
	// with the line it now covers.
	mut c := Ctx{}
	c.resp.keep_header_custom('X-Request-Id', 'id-1') or {}
	c.resp.set_header_custom('X-Request-Id', 'id-2') or {}
	c.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	assert c.resp.header_custom('X-Request-Id') == 'id-2', 'expected the replacement to stay committed, got "${c.resp.header_custom('X-Request-Id')}"'
}

fn test_render_error_reads_the_request_accept_header() {
	mut c := Ctx{
		req: Request{
			raw: &RawRequest{
				method:  'GET'.bytes()
				path:    '/x'.bytes()
				headers: 'Accept: application/problem+json\r\n'.bytes()
			}
		}
	}
	c.render_error(fail(status: 404, code: 'not_found', message: 'gone'))
	assert c.resp.content_type == content_type_problem, c.resp.content_type
	assert response_text(c.resp.snapshot()).contains('"code":"not_found"'), response_text(c.resp.snapshot())
}

// DevPageApp is the application struct of the dev-page tests, so this file
// compiles on its own as well as inside the package.
@[heap]
struct DevPageApp {}

fn dev_page_handler(mut c Ctx) ! {
	c.resp.text('ok')
}

// dev_page_app returns an application with a route table a 404 can be matched
// against.
fn dev_page_app(env Env) !&App {
	mut app := new(&DevPageApp{})
	app.env = env
	app.routes(fn (mut r Router) ! {
		r.get('/users', dev_page_handler)!
		r.get('/users/{id}', dev_page_handler, name: 'user')!
		r.get('/health', dev_page_handler)!
	})!
	return app
}

// dev_ctx returns a context that belongs to `app` and carries a raw request, which
// is what the dev page reads its facts from.
fn dev_ctx(app &App, path string) Ctx {
	mut c := Ctx{}
	c.req.app_ptr = app
	c.req.method = .get
	c.req.raw = &RawRequest{
		method:  'GET'.bytes()
		path:    path.bytes()
		headers: 'Accept: text/html\r\n'.bytes()
	}
	return c
}

fn test_dev_page_shows_the_request_identity() {
	app := dev_page_app(.dev)!
	mut c := dev_ctx(app, '/users/42')
	c.resp.keep_header_custom('X-Request-Id', 'id-7') or {}
	c.req.route = '/users/{id}'
	c.render_error(fail(status: 500, code: 'internal', message: 'boom'))
	value := response_text(c.resp.snapshot())
	assert value.contains('<dt>Method</dt><dd>GET</dd>'), value
	assert value.contains('<dt>Target</dt><dd>/users/42</dd>'), value
	assert value.contains('<dt>Route</dt><dd>/users/{id}</dd>'), value
	assert value.contains('<dt>Request id</dt><dd>id-7</dd>'), value
	assert value.contains('boom'), value
	assert value.contains('No stack trace'), value
}

fn test_dev_page_suggests_a_near_pattern_on_a_404() {
	app := dev_page_app(.dev)!
	mut c := dev_ctx(app, '/userz/42')
	c.render_error(fail(status: 404, code: 'not_found', message: 'no route'))
	value := response_text(c.resp.snapshot())
	assert value.contains('<h2>Did you mean</h2>'), value
	assert value.contains('/users/{id}'), value
	assert !value.contains('No stack trace'), value
}

fn test_dev_page_escapes_the_request_target() {
	app := dev_page_app(.dev)!
	mut c := dev_ctx(app, '/users/<script>alert(1)</script>')
	c.render_error(fail(status: 404, code: 'not_found', message: 'no route'))
	value := response_text(c.resp.snapshot())
	assert value.contains('&lt;script&gt;'), value
	assert !value.contains('<script>'), value
}

fn test_dev_page_omits_suggestions_outside_a_404() {
	app := dev_page_app(.dev)!
	mut c := dev_ctx(app, '/userz/42')
	c.render_error(fail(status: 403, code: 'forbidden', message: 'nope'))
	value := response_text(c.resp.snapshot())
	assert !value.contains('Did you mean'), value
}

fn test_prod_page_carries_no_facts() {
	app := dev_page_app(.prod)!
	mut c := dev_ctx(app, '/users/42')
	c.req.route = '/users/{id}'
	c.render_error(fail(status: 500, code: 'internal', message: 'secret detail'))
	value := response_text(c.resp.snapshot())
	assert value.contains('500 internal'), value
	assert !value.contains('secret detail'), value
	assert !value.contains('<dl>'), value
	assert !value.contains('/users/42'), value
}

fn test_suggest_routes_orders_by_distance_and_caps() {
	mut routes := []RouteInfo{}
	for path in ['/users', '/userss', '/usersz', '/user', '/health'] {
		routes << RouteInfo{
			method: .get
			path:   path
		}
	}
	suggestions := suggest_routes(routes, '/users')
	assert suggestions.len == max_suggestions, '${suggestions.len}'
	assert suggestions[0].path == '/users'
	assert suggest_routes(routes, '/nothing-like-it').len == 0
	assert suggest_routes(routes, '').len == 0
}

fn test_route_shape_replaces_each_placeholder() {
	assert route_shape('/users/{id}') == '/users/*'
	assert route_shape('/files/{*rest}') == '/files/*'
	assert route_shape('/health') == '/health'
	assert route_shape('/') == '/'
}

fn test_route_distance_costs_nothing_for_a_placeholder() {
	assert route_distance('/users/*', '/users/42', 2) == 0
	assert route_distance('/users/*', '/userz/42', 2) == 1
	assert route_distance('/users/*', '/health/42', 2) == 3
	assert route_distance('/users', '/users/42', 2) == 3
}

fn test_edit_distance_stops_past_the_limit() {
	assert edit_distance('/users', '/users', 2) == 0
	assert edit_distance('/users', '/userz', 2) == 1
	assert edit_distance('/users', '/user', 2) == 1
	assert edit_distance('/users', '/health', 2) == 3
	assert edit_distance('/users', '/completely/different', 2) == 3
}
