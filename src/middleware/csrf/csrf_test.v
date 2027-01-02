module csrf

import vix
import vix.middleware.session
import vix.test

// CsrfState is the application struct the tests hand to `vix.new`.
struct CsrfState {}

// csrf_app builds an application with the session and the csrf middleware installed
// globally. `/form` renders the token, `/change` answers a POST and `/read` answers a
// GET, so a safe method can be checked without a token.
fn csrf_app() !&vix.App {
	store := session.MemoryStore.new()!
	app := vix.new(&CsrfState{})
	app.use(session.new(store, secure: false))
	app.use(new())
	app.routes(fn (mut r vix.Router) ! {
		r.get('/form', fn (mut c vix.Ctx) ! {
			c.resp.text(token(c))
		})!
		r.post('/change', fn (mut c vix.Ctx) ! {
			c.resp.text('changed')
		})!
		r.get('/read', fn (mut c vix.Ctx) ! {
			c.resp.text('read')
		})!
		r.get('/rotate', fn (mut c vix.Ctx) ! {
			rotate(c)
			c.resp.text(token(c))
		})!
	})!
	return app
}

// csrf_token returns the token a fresh client gets from `/form`, with the jar on so
// the session cookie is sent back.
fn csrf_token(mut client test.Client) string {
	client.cookie_jar(true)
	return client.get('/form').text()
}

fn test_a_form_request_carries_a_token_and_a_session() {
	app := csrf_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	r := client.get('/form')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.cookies().len == 1, 'expected a session cookie, got ${r.cookies().len}'
	assert r.text().len == 22, 'expected a base64url token, got "${r.text()}"'
}

fn test_a_post_with_the_header_token_passes() {
	app := csrf_app()!
	mut client := test.new(app)
	value := csrf_token(mut client)
	r := client.header_custom('X-CSRF-Token', value).post('/change')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.text() == 'changed'
}

fn test_a_post_without_a_token_is_a_403() {
	app := csrf_app()!
	mut client := test.new(app)
	value := csrf_token(mut client)
	assert value != ''
	r := client.post('/change')
	assert r.status() == 403, 'expected 403, got ${r.status()}'
	assert r.text().contains('csrf'), r.text()
}

fn test_a_post_with_a_wrong_token_is_a_403() {
	app := csrf_app()!
	mut client := test.new(app)
	csrf_token(mut client)
	r := client.header_custom('X-CSRF-Token', 'not-the-token').post('/change')
	assert r.status() == 403, 'expected 403, got ${r.status()}'
	assert r.text().contains('does not match'), r.text()
}

fn test_a_post_with_the_form_field_passes() {
	app := csrf_app()!
	mut client := test.new(app)
	value := csrf_token(mut client)
	r := client.form({
		'_csrf_token': value
		'name':        'value'
	}).post('/change')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
}

fn test_a_form_content_type_is_matched_case_insensitively() {
	app := csrf_app()!
	mut client := test.new(app)
	value := csrf_token(mut client)
	r := client.header(.content_type, 'Application/X-WWW-Form-Urlencoded; Charset=UTF-8').body('_csrf_token=${value}&name=value'.bytes()).post('/change')
	assert r.status() == 200, 'expected 200, got ${r.status()}: ${r.text()}'
	assert r.text() == 'changed'
}

fn test_a_safe_method_needs_no_token() {
	app := csrf_app()!
	mut client := test.new(app)
	r := client.get('/read')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
}

fn test_the_token_is_stable_within_a_session() {
	app := csrf_app()!
	mut client := test.new(app)
	first := csrf_token(mut client)
	second := client.get('/form').text()
	assert first == second, 'expected "${first}", got "${second}"'
}

fn test_a_token_from_another_session_is_rejected() {
	app := csrf_app()!
	mut first := test.new(app)
	mut second := test.new(app)
	other := csrf_token(mut first)
	csrf_token(mut second)
	r := second.header_custom('X-CSRF-Token', other).post('/change')
	assert r.status() == 403, 'expected 403, got ${r.status()}'
}

fn test_a_chain_without_the_session_middleware_names_it() {
	app := vix.new(&CsrfState{})
	app.use(new())
	app.routes(fn (mut r vix.Router) ! {
		r.post('/change', fn (mut c vix.Ctx) ! {
			c.resp.text('changed')
		})!
	})!
	mut client := test.new(app)
	r := client.header_custom('X-CSRF-Token', 'x').post('/change')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.text().contains('install session.new'), r.text()
}

fn test_token_without_the_session_middleware_is_empty() {
	app := vix.new(&CsrfState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/form', fn (mut c vix.Ctx) ! {
			c.resp.text('[${token(c)}]')
		})!
	})!
	mut client := test.new(app)
	assert client.get('/form').text() == '[]'
}

fn test_rotate_mints_a_new_token_and_retires_the_old_one() {
	app := csrf_app()!
	mut client := test.new(app)
	before := csrf_token(mut client)
	after := client.get('/rotate').text()
	assert after != before, 'a rotation must mint a new token'
	assert client.get('/form').text() == after, 'the rotated token is the one the session keeps'
	r := client.header_custom('X-CSRF-Token', before).post('/change')
	assert r.status() == 403, 'the retired token must be refused, got ${r.status()}'
	assert client.header_custom('X-CSRF-Token', after).post('/change').status() == 200
}

fn test_rotate_without_a_session_does_nothing() {
	app := vix.new(&CsrfState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/rotate', fn (mut c vix.Ctx) ! {
			rotate(c)
			c.resp.text('rotated')
		})!
	})!
	mut client := test.new(app)
	assert client.get('/rotate').text() == 'rotated'
}
