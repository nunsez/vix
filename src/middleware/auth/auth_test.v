module auth

import vix
import vix.middleware.csrf
import vix.middleware.session
import vix.test

// AuthState is the application struct the tests hand to `vix.new`.
struct AuthState {}

// AuthUser is the value the loader returns and a handler reads through `user`.
struct AuthUser {
	id   string
	name string
}

// load_user stands in for a database lookup: one user exists, and every other id is
// an error.
fn load_user(id string) !&AuthUser {
	if id == '42' {
		return &AuthUser{
			id:   '42'
			name: 'ada'
		}
	}
	return error('no user with id "${id}"')
}

// auth_app builds an application with the session and the auth middleware installed
// globally and the routes the tests drive.
fn auth_app() !&vix.App {
	store := session.MemoryStore.new()!
	app := vix.new(&AuthState{})
	app.use(session.new(store, secure: false))
	app.use(csrf.new())
	app.use(new[AuthUser](load_user))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/login', fn (mut c vix.Ctx) ! {
			login(mut c, '42')!
			c.resp.text('logged in')
		})!
		r.get('/login-stale', fn (mut c vix.Ctx) ! {
			login(mut c, '99')!
			c.resp.text('logged in')
		})!
		r.get('/logout', fn (mut c vix.Ctx) ! {
			logout(mut c)!
			c.resp.text('bye')
		})!
		r.get('/form', fn (mut c vix.Ctx) ! {
			c.resp.text(csrf.token(c))
		})!
		r.get('/me', fn (mut c vix.Ctx) ! {
			c.resp.text(id(c) or { 'anonymous' })
		})!
		r.get('/name', fn (mut c vix.Ctx) ! {
			user := user[AuthUser](c) or {
				c.resp.text('anonymous')
				return
			}
			c.resp.text(user.name)
		})!
		r.group('/admin', fn (mut g vix.Group) ! {
			g.use(require[AuthUser]())
			g.get('/secret', fn (mut c vix.Ctx) ! {
				c.resp.text('secret')
			})!
		})!
	})!
	return app
}

fn test_login_makes_the_user_reachable() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	assert client.get('/me').text() == 'anonymous'
	assert client.get('/name').text() == 'anonymous'
	client.get('/login')
	assert client.get('/me').text() == '42'
	assert client.get('/name').text() == 'ada'
}

fn test_a_guarded_route_is_a_401_before_a_login() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	r := client.get('/admin/secret')
	assert r.status() == 401, 'expected 401, got ${r.status()}'
	assert r.text().contains('unauthorized'), r.text()
}

fn test_a_guarded_route_passes_after_a_login() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/login')
	r := client.get('/admin/secret')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.text() == 'secret'
}

fn test_logout_drops_the_user() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/login')
	assert client.get('/me').text() == '42'
	client.get('/logout')
	assert client.get('/me').text() == 'anonymous'
	assert client.get('/name').text() == 'anonymous'
	assert client.get('/admin/secret').status() == 401
}

fn test_a_login_rotates_the_session_identity() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/me')
	before := client.get('/me').cookies()
	client.get('/login')
	cookie := client.get('/me').cookies()
	assert before.len == 0, 'an anonymous request must not write a session'
	assert cookie.len == 0, 'a read must not rewrite the session'
}

fn test_a_stale_id_leaves_the_request_anonymous() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/login-stale')
	assert client.get('/me').text() == '99', 'the session keeps the id the handler wrote'
	assert client.get('/name').text() == 'anonymous', 'the loader rejected the id'
	assert client.get('/admin/secret').status() == 401
}

fn test_login_without_a_session_middleware_is_an_error() {
	app := vix.new(&AuthState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/login', fn (mut c vix.Ctx) ! {
			login(mut c, '42')!
			c.resp.text('logged in')
		})!
	})!
	mut client := test.new(app)
	r := client.get('/login')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.text().contains('no state value under key'), r.text()
}

fn test_login_rejects_an_empty_id() {
	app := vix.new(&AuthState{})
	store := session.MemoryStore.new()!
	app.use(session.new(store, secure: false))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/login', fn (mut c vix.Ctx) ! {
			login(mut c, '')!
			c.resp.text('logged in')
		})!
	})!
	mut client := test.new(app)
	r := client.get('/login')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.text().contains('needs a user id'), r.text()
}

fn test_login_rotates_the_csrf_token() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	before := client.get('/form').text()
	assert before.len == 22, 'expected a token, got "${before}"'
	client.get('/login')
	after := client.get('/form').text()
	assert after.len == 22, 'expected a token, got "${after}"'
	assert after != before, 'a login must not keep the token handed out before it'
}

fn test_logout_rotates_the_csrf_token() {
	app := auth_app()!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/login')
	before := client.get('/form').text()
	assert before.len == 22, 'expected a token, got "${before}"'
	client.get('/logout')
	after := client.get('/form').text()
	assert after.len == 22, 'expected a token, got "${after}"'
	assert after != before, 'a logout must not keep the token handed out before it'
}
