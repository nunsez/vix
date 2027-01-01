module test

import vix

// CookieState is the app struct of this file; the handlers only read the request.
@[heap]
struct CookieState {}

// cookie_fixture returns an application with one route per cookie shape.
fn cookie_fixture() !&vix.App {
	app := vix.new(&CookieState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/set', fn (mut c vix.Ctx) ! {
			c.resp.set_cookie('sid', 'abc', max_age: 60, http_only: true)!
			c.resp.set_cookie('admin', 'yes', path: '/admin', max_age: 60, http_only: false)!
			c.resp.text('set')
		})!
		r.get('/set-session', fn (mut c vix.Ctx) ! {
			c.resp.set_cookie('session', 'xyz')!
			c.resp.text('set')
		})!
		r.get('/set-default-path', fn (mut c vix.Ctx) ! {
			c.resp.append_header(.set_cookie, 'dp=1')!
			c.resp.text('set')
		})!
		r.get('/set-secure', fn (mut c vix.Ctx) ! {
			c.resp.set_cookie('secure', '1', secure: true)!
			c.resp.text('set')
		})!
		r.get('/set-domain', fn (mut c vix.Ctx) ! {
			c.resp.set_cookie('domain', '1', domain: 'example.com')!
			c.resp.text('set')
		})!
		r.get('/delete', fn (mut c vix.Ctx) ! {
			c.resp.set_cookie('sid', '', max_age: -1)!
			c.resp.text('deleted')
		})!
		r.get('/expire', fn (mut c vix.Ctx) ! {
			c.resp.append_header(.set_cookie, 'sid=; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT')!
			c.resp.text('expired')
		})!
		r.get('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text('${c.req.cookie('sid')}|${c.req.cookie('admin')}|${c.req.cookie('session')}|${c.req.cookie('secure')}|${c.req.cookie('domain')}|${c.req.cookie('dp')}')
		})!
		r.get('/admin/echo', fn (mut c vix.Ctx) ! {
			c.resp.text('${c.req.cookie('sid')}|${c.req.cookie('admin')}')
		})!
		r.get('/admin/cookie-header', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.header(.cookie))
		})!
		r.get('/sub/set-default-path', fn (mut c vix.Ctx) ! {
			c.resp.append_header(.set_cookie, 'dp=1')!
			c.resp.text('set')
		})!
		r.get('/sub/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.cookie('dp'))
		})!
	})!
	return app
}

fn test_cookies_parses_the_set_cookie_attributes() {
	mut c := new(cookie_fixture()!)
	r := c.get('/set')
	cookies := r.cookies()
	assert cookies.len == 2, cookies.str()
	sid := cookies[0]
	assert sid.name == 'sid'
	assert sid.value == 'abc'
	assert sid.path == '/'
	assert sid.max_age == 60
	assert sid.http_only
	assert sid.same_site == 'lax'
	admin := cookies[1]
	assert admin.name == 'admin'
	assert admin.path == '/admin'
	assert !admin.http_only
}

fn test_the_cookie_jar_is_off_by_default() {
	mut c := new(cookie_fixture()!)
	c.get('/set')
	assert c.get('/echo').text() == '|||||'
}

fn test_the_cookie_jar_sends_matching_cookies() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set')
	assert c.get('/echo').text() == 'abc|||||'
	assert c.get('/admin/echo').text() == 'abc|yes'
}

fn test_the_cookie_jar_keeps_a_session_cookie() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set-session')
	assert c.get('/echo').text().starts_with('||xyz|')
}

fn test_the_cookie_jar_deletes_on_max_age() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set')
	assert c.get('/echo').text().starts_with('abc|')
	c.get('/delete')
	assert c.get('/echo').text().starts_with('|')
}

fn test_the_cookie_jar_deletes_on_expires() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set')
	c.get('/expire')
	assert c.get('/echo').text().starts_with('|')
}

fn test_the_cookie_jar_ignores_secure_and_domain_for_sending() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set-secure')
	c.get('/set-domain')
	assert c.get('/echo').text() == '|||1|1|'
}

fn test_the_cookie_jar_uses_the_default_path() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/sub/set-default-path')
	assert c.get('/sub/echo').text() == '1'
	assert c.get('/echo').text() == '|||||'
}

fn test_the_cookie_jar_keeps_same_name_cookies_for_different_paths() {
	mut c := new(cookie_fixture()!)
	c.set_cookie('sid', 'root', path: '/')
	c.set_cookie('sid', 'admin', path: '/admin')
	header := c.get('/admin/cookie-header').text()
	assert header.contains('sid=root'), header
	assert header.contains('sid=admin'), header
}

fn test_an_explicit_cookie_overrides_the_jar_for_one_request() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set')
	assert c.cookie('sid', 'override').get('/echo').text().starts_with('override|')
	// The one-request cookie is dropped; the jar value is back.
	assert c.get('/echo').text().starts_with('abc|')
}

fn test_clear_cookies_drops_the_jar() {
	mut c := new(cookie_fixture()!)
	c.cookie_jar(true)
	c.get('/set')
	c.clear_cookies()
	assert c.get('/echo').text() == '|||||'
}

fn test_set_cookie_seeds_the_jar_and_turns_it_on() {
	mut c := new(cookie_fixture()!)
	// No cookie_jar call: a seeded cookie is only useful if it is sent.
	c.set_cookie('sid', 'seeded')
	assert c.get('/echo').text().starts_with('seeded|')
}

fn test_set_cookie_respects_the_path() {
	mut c := new(cookie_fixture()!)
	c.set_cookie('admin', 'yes', path: '/admin')
	assert c.get('/echo').text() == '|||||'
	assert c.get('/admin/echo').text() == '|yes'
}

fn test_set_cookie_keeps_a_session_cookie_across_requests() {
	mut c := new(cookie_fixture()!)
	c.set_cookie('session', 'xyz')
	assert c.get('/echo').text().starts_with('||xyz|')
	assert c.get('/echo').text().starts_with('||xyz|')
}

fn test_set_cookie_is_replaced_by_a_response() {
	mut c := new(cookie_fixture()!)
	c.set_cookie('sid', 'old')
	c.get('/set')
	// The response set `sid=abc`; the jar follows the response, not the seed.
	assert c.get('/echo').text().starts_with('abc|')
}

fn test_set_cookie_with_a_negative_max_age_removes() {
	mut c := new(cookie_fixture()!)
	c.set_cookie('sid', 'seeded')
	assert c.get('/echo').text().starts_with('seeded|')
	c.set_cookie('sid', '', max_age: -1)
	assert c.get('/echo').text() == '|||||'
}
