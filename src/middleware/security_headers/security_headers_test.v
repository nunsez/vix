module security_headers

import vix
import vix.test

// SecurityHeadersState is the application struct the middleware tests hand to
// `vix.new`. The middleware needs an application to run in and nothing else.
struct SecurityHeadersState {}

// security_headers_app builds an application with the middleware installed
// globally and three routes: one that answers, one that fails and one that panics.
fn security_headers_app(opts SecurityHeadersOpts) !&vix.App {
	app := vix.new(&SecurityHeadersState{})
	app.use(new(opts))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ok', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 500, code: 'boom', message: 'boom')
		})!
		r.get('/panic', fn (mut _ vix.Ctx) ! {
			panic('boom from handler')
		})!
	})!
	return app
}

fn test_default_headers_are_written_on_success_error_and_404() {
	app := security_headers_app(SecurityHeadersOpts{})!
	mut client := test.new(app)
	for target in ['/ok', '/boom', '/missing'] {
		r := client.get(target)
		assert r.header_custom('X-Content-Type-Options') == 'nosniff', '${target}: expected nosniff, got "${r.header_custom('X-Content-Type-Options')}"'
		assert r.header_custom('X-Frame-Options') == 'DENY', '${target}: expected DENY, got "${r.header_custom('X-Frame-Options')}"'
		assert r.header_custom('Referrer-Policy') == 'strict-origin-when-cross-origin', '${target}: expected the referrer policy, got "${r.header_custom('Referrer-Policy')}"'
		assert r.header_custom('Strict-Transport-Security') == '', '${target}: HSTS must be opt-in'
		assert r.header_custom('Content-Security-Policy') == '', '${target}: CSP must be opt-in'
		assert r.header_custom('Permissions-Policy') == '', '${target}: Permissions-Policy must be opt-in'
	}
	assert client.get('/ok').status() == 200
	assert client.get('/boom').status() == 500
	assert client.get('/missing').status() == 404
}

fn test_the_headers_survive_a_panic() {
	app := security_headers_app(SecurityHeadersOpts{})!
	mut client := test.new(app)
	r := client.get('/panic')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.header_custom('X-Content-Type-Options') == 'nosniff', 'expected nosniff, got "${r.header_custom('X-Content-Type-Options')}"'
	assert r.header_custom('X-Frame-Options') == 'DENY', 'expected DENY, got "${r.header_custom('X-Frame-Options')}"'
}

fn test_custom_headers_and_opt_outs() {
	opts := SecurityHeadersOpts{
		content_type_options:    false
		frame_options:           ''
		referrer_policy:         ''
		content_security_policy: "default-src 'self'"
		permissions_policy:      'geolocation=()'
		hsts_max_age:            31536000
		hsts_include_subdomains: true
		hsts_preload:            true
	}
	app := security_headers_app(opts)!
	mut client := test.new(app)
	r := client.get('/ok')
	assert r.header_custom('X-Content-Type-Options') == '', 'expected no nosniff'
	assert r.header_custom('X-Frame-Options') == '', 'expected no X-Frame-Options'
	assert r.header_custom('Referrer-Policy') == '', 'expected no Referrer-Policy'
	assert r.header_custom('Content-Security-Policy') == "default-src 'self'", 'got "${r.header_custom('Content-Security-Policy')}"'
	assert r.header_custom('Permissions-Policy') == 'geolocation=()', 'got "${r.header_custom('Permissions-Policy')}"'
	assert r.header_custom('Strict-Transport-Security') == 'max-age=31536000; includeSubDomains; preload', 'got "${r.header_custom('Strict-Transport-Security')}"'
}

fn test_hsts_without_the_flags_is_only_max_age() {
	app := security_headers_app(SecurityHeadersOpts{
		hsts_max_age: 60
	})!
	mut client := test.new(app)
	r := client.get('/ok')
	assert r.header_custom('Strict-Transport-Security') == 'max-age=60', 'got "${r.header_custom('Strict-Transport-Security')}"'
}

fn test_a_bad_configuration_is_rejected() {
	assert rejects(SecurityHeadersOpts{
		hsts_max_age: -1
	}), 'expected a panic for a negative hsts_max_age'
	assert rejects(SecurityHeadersOpts{
		hsts_include_subdomains: true
	}), 'expected a panic for includeSubDomains without max_age'
	assert rejects(SecurityHeadersOpts{
		hsts_preload: true
	}), 'expected a panic for preload without max_age'
	assert rejects(SecurityHeadersOpts{
		content_security_policy: "default-src 'self'\nscript-src 'none'"
	}), 'expected a panic for a newline in CSP'
	assert rejects(SecurityHeadersOpts{
		frame_options: 'DENY\r\nX-Injected: 1'
	}), 'expected a panic for a control character'
}

// rejects reports whether `new` panics for these options. `recover()` must be
// called directly in a defer block, and the answer travels through a pointer.
fn rejects(opts SecurityHeadersOpts) bool {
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
