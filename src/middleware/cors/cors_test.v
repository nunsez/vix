module cors

import vix
import vix.test

// CorsState is the application struct the middleware tests hand to `vix.new`. The
// middleware needs an application to run in and nothing else.
struct CorsState {}

// cors_app builds an application with the middleware installed globally and three
// routes: a `GET`, a `POST` and a handler that fails. None of them is an `OPTIONS`
// route, so a preflight is answered by the middleware or by the dispatcher.
fn cors_app(opts CorsOpts) !&vix.App {
	app := vix.new(&CorsState{})
	app.use(new(opts))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.post('/submit', fn (mut c vix.Ctx) ! {
			c.resp.text('created')
		})!
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 500, code: 'boom', message: 'boom')
		})!
	})!
	return app
}

// preflight is the request a browser sends before a cross-origin `POST` with a
// custom header.
fn preflight(client &test.Client, target string) &test.TestResponse {
	return client.header(vix.HeaderName.origin, 'https://app.example').header(vix.HeaderName.access_control_request_method,
		'POST').header(vix.HeaderName.access_control_request_headers, 'X-Token, Content-Type').options(target)
}

fn test_a_simple_request_gets_a_wildcard_origin() {
	app := cors_app(CorsOpts{})!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').get('/health')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected "*", got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
	assert r.header(vix.HeaderName.vary) == '', 'expected no Vary for a wildcard, got "${r.header(vix.HeaderName.vary)}"'
}

fn test_a_preflight_is_answered_before_the_router() {
	app := cors_app(CorsOpts{})!
	mut client := test.new(app)
	r := preflight(client, '/submit')
	assert r.status() == 204, 'expected 204, got ${r.status()}'
	assert r.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected "*", got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
	assert r.header(vix.HeaderName.access_control_allow_methods).contains('POST'), 'expected POST in "${r.header(vix.HeaderName.access_control_allow_methods)}"'
	assert r.header(vix.HeaderName.access_control_allow_headers) == 'X-Token, Content-Type', 'expected the requested headers echoed, got "${r.header(vix.HeaderName.access_control_allow_headers)}"'
	assert r.header(vix.HeaderName.access_control_max_age) == '600', 'expected "600", got "${r.header(vix.HeaderName.access_control_max_age)}"'
	assert r.header(vix.HeaderName.vary).contains(vix.HeaderName.access_control_request_method.str()), 'expected the preflight Vary, got "${r.header(vix.HeaderName.vary)}"'
	// The dispatcher answers an automatic OPTIONS with `Allow`; the middleware
	// answered this one itself, before the match.
	assert r.header(vix.HeaderName.allow) == '', 'expected no Allow from the dispatcher, got "${r.header(vix.HeaderName.allow)}"'
}

fn test_a_preflight_needs_no_route() {
	app := cors_app(CorsOpts{})!
	mut client := test.new(app)
	r := preflight(client, '/nothing-here')
	assert r.status() == 204, 'expected 204, got ${r.status()}'
	assert r.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected the middleware to answer, got no origin'
}

fn test_a_listed_origin_is_echoed_with_vary() {
	app := cors_app(CorsOpts{ origins: ['https://app.example'] })!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').get('/health')
	assert r.header(vix.HeaderName.access_control_allow_origin) == 'https://app.example', 'expected the origin echoed, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
	assert r.header(vix.HeaderName.vary) == vix.HeaderName.origin.str(), 'expected "Origin", got "${r.header(vix.HeaderName.vary)}"'
}

fn test_an_unlisted_origin_gets_no_cors_headers() {
	app := cors_app(CorsOpts{ origins: ['https://app.example'] })!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://evil.example').get('/health')
	assert r.status() == 200, 'expected the request to run, got ${r.status()}'
	assert r.header(vix.HeaderName.access_control_allow_origin) == '', 'expected no grant, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
}

fn test_a_preflight_for_an_unlisted_origin_gets_no_cors_headers() {
	app := cors_app(CorsOpts{ origins: ['https://app.example'] })!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://evil.example').header(vix.HeaderName.access_control_request_method,
		'POST').options('/submit')
	assert r.header(vix.HeaderName.access_control_allow_origin) == '', 'expected no grant, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
	assert r.header(vix.HeaderName.allow) == 'POST, OPTIONS', 'expected the dispatcher to answer, got "${r.header(vix.HeaderName.allow)}"'
}

fn test_credentials_echo_the_origin() {
	opts := CorsOpts{
		origins:     ['https://app.example']
		credentials: true
	}
	app := cors_app(opts)!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').get('/health')
	assert r.header(vix.HeaderName.access_control_allow_origin) == 'https://app.example', 'expected the origin echoed, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
	assert r.header(vix.HeaderName.access_control_allow_credentials) == 'true', 'expected "true", got "${r.header(vix.HeaderName.access_control_allow_credentials)}"'
	assert r.header(vix.HeaderName.vary) == vix.HeaderName.origin.str(), 'expected "Origin", got "${r.header(vix.HeaderName.vary)}"'
}

fn test_a_configured_header_list_restricts_a_preflight() {
	app := cors_app(CorsOpts{ headers: ['Content-Type'] })!
	mut client := test.new(app)
	ok := client.header(vix.HeaderName.origin, 'https://app.example').header(vix.HeaderName.access_control_request_method,
		'POST').header(vix.HeaderName.access_control_request_headers, 'content-type').options('/submit')
	assert ok.header(vix.HeaderName.access_control_allow_headers) == 'Content-Type', 'expected "Content-Type", got "${ok.header(vix.HeaderName.access_control_allow_headers)}"'
	assert ok.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected a granted preflight, got no origin'
	bad := client.header(vix.HeaderName.origin, 'https://app.example').header(vix.HeaderName.access_control_request_method,
		'POST').header(vix.HeaderName.access_control_request_headers, 'X-Token').options('/submit')
	assert bad.header(vix.HeaderName.access_control_allow_origin) == '', 'expected no grant for an unlisted header, got "${bad.header(vix.HeaderName.access_control_allow_origin)}"'
}

fn test_a_preflight_for_an_unlisted_method_gets_no_grant() {
	app := cors_app(CorsOpts{ methods: ['GET'] })!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').header(vix.HeaderName.access_control_request_method,
		'DELETE').options('/submit')
	assert r.header(vix.HeaderName.access_control_allow_origin) == '', 'expected no grant for DELETE, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
}

fn test_a_preflight_carries_credentials() {
	opts := CorsOpts{
		origins:     ['https://app.example']
		credentials: true
	}
	app := cors_app(opts)!
	mut client := test.new(app)
	r := preflight(client, '/submit')
	assert r.status() == 204, 'expected 204, got ${r.status()}'
	assert r.header(vix.HeaderName.access_control_allow_origin) == 'https://app.example', 'expected the origin echoed, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
	assert r.header(vix.HeaderName.access_control_allow_credentials) == 'true', 'expected "true", got "${r.header(vix.HeaderName.access_control_allow_credentials)}"'
}

fn test_a_preflight_without_requested_headers_omits_the_header() {
	app := cors_app(CorsOpts{})!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').header(vix.HeaderName.access_control_request_method,
		'POST').options('/submit')
	assert r.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected a grant, got none'
	assert r.header(vix.HeaderName.access_control_allow_headers) == '', 'expected no Allow-Headers, got "${r.header(vix.HeaderName.access_control_allow_headers)}"'
}

fn test_a_granted_preflight_precedes_an_options_route() {
	app := vix.new(&CorsState{})
	app.use(new(CorsOpts{}))
	app.routes(fn (mut r vix.Router) ! {
		r.options('/submit', fn (mut c vix.Ctx) ! {
			c.resp.text('route')
		})!
	})!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').header(vix.HeaderName.access_control_request_method,
		'POST').options('/submit')
	assert r.status() == 204, 'expected 204, got ${r.status()}'
	assert r.text() == '', 'expected the middleware to answer, got "${r.text()}"'
	assert r.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected a grant, got none'
}

fn test_expose_headers_are_written() {
	app := cors_app(CorsOpts{ expose_headers: ['X-Total-Count'] })!
	mut client := test.new(app)
	r := client.header(vix.HeaderName.origin, 'https://app.example').get('/health')
	assert r.header(vix.HeaderName.access_control_expose_headers) == 'X-Total-Count', 'expected "X-Total-Count", got "${r.header(vix.HeaderName.access_control_expose_headers)}"'
}

fn test_zero_max_age_omits_the_header() {
	app := cors_app(CorsOpts{ max_age: 0 })!
	mut client := test.new(app)
	r := preflight(client, '/submit')
	assert r.header(vix.HeaderName.access_control_max_age) == '', 'expected no Max-Age, got "${r.header(vix.HeaderName.access_control_max_age)}"'
}

fn test_the_grant_survives_an_error_response() {
	app := cors_app(CorsOpts{})!
	mut client := test.new(app)
	boom := client.header(vix.HeaderName.origin, 'https://app.example').get('/boom')
	assert boom.status() == 500, 'expected 500, got ${boom.status()}'
	assert boom.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected the grant on a 500, got "${boom.header(vix.HeaderName.access_control_allow_origin)}"'
	missing := client.header(vix.HeaderName.origin, 'https://app.example').get('/missing')
	assert missing.status() == 404, 'expected 404, got ${missing.status()}'
	assert missing.header(vix.HeaderName.access_control_allow_origin) == '*', 'expected the grant on a 404, got "${missing.header(vix.HeaderName.access_control_allow_origin)}"'
}

fn test_an_origin_header_is_required() {
	app := cors_app(CorsOpts{})!
	mut client := test.new(app)
	r := client.get('/health')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(vix.HeaderName.access_control_allow_origin) == '', 'expected no grant without an Origin, got "${r.header(vix.HeaderName.access_control_allow_origin)}"'
}

struct BadCors {
	opts CorsOpts
}

const bad_configs = [
	BadCors{CorsOpts{
		credentials: true
	}},
	BadCors{CorsOpts{
		origins: ['*', 'https://app.example']
	}},
	BadCors{CorsOpts{
		max_age: -1
	}},
	BadCors{CorsOpts{
		origins: ['https://app.example, https://evil.example']
	}},
	BadCors{CorsOpts{
		methods: ['GET POST']
	}},
	BadCors{CorsOpts{
		headers: ['']
	}},
	BadCors{CorsOpts{
		methods: ['*']
	}},
	BadCors{CorsOpts{
		headers: ['*']
	}},
]

fn test_a_bad_configuration_is_rejected() {
	for case in bad_configs {
		assert rejects(case.opts), 'expected a panic for ${case.opts}'
	}
}

// rejects reports whether `new` panics for these options. `recover()` must be
// called directly in a defer block, and a function that recovers returns the zero
// value of its result type, so the answer travels through a pointer.
fn rejects(opts CorsOpts) bool {
	mut panicked := false
	panics(&panicked, fn [opts] () {
		new(opts)
	})
	return panicked
}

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
