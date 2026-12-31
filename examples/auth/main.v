module main

import crypto.sha256
import crypto.subtle
import encoding.base64
import os
import vix
import vix.http1
import vix.socket_server
import vix.middleware.auth
import vix.middleware.csrf
import vix.middleware.session

// State is the application state: what a handler reaches through `c.app[State]()`.
// The users live here, in a map, because an example has no database; a real
// application asks its store and the rest of the code does not change.
@[heap]
struct State {
	users map[string]User
}

// User is the value the auth middleware loads for a session and a handler reads
// through `auth.user[User](c)`. The password is stored as a salted hash and never as
// the text the client sent.
struct User {
	id            string
	email         string
	name          string
	salt          string
	password_hash string
}

// hash_password returns the salted hash the example stores. It shows the shape and not
// a recommendation: a single SHA-256 is fast, which is exactly what a password hash
// must not be. A real application uses argon2id or bcrypt, with a per-user salt and a
// cost factor; the store here is a map in the process, so the example keeps the
// dependency list empty and says so.
fn hash_password(salt string, password string) string {
	return base64.url_encode(sha256.sum('${salt}:${password}'.bytes()))
}

// password_matches compares the hash of what the client sent with the hash on the user.
// The comparison is constant time, so the time it takes does not narrow the answer down
// byte by byte.
fn password_matches(user User, password string) bool {
	given := hash_password(user.salt, password)
	return subtle.constant_time_compare(given.bytes(), user.password_hash.bytes()) == 1
}

// session_secret is the key the cookie is signed with. An example reads it from the
// environment with a development fallback; a deployment has no fallback, because a
// session signed with a value from a repository is a session any reader can forge.
fn session_secret() string {
	return os.getenv_opt('SESSION_SECRET') or { 'dev-only-secret-change-me' }
}

// build returns the whole application — state, middleware and routes — so a test
// drives the routes the binary serves. `main` only adds the transport.
fn build() !&vix.App {
	salt := 'a-per-user-salt'
	state := &State{
		users: {
			'ada@example.com': User{
				id:            '1'
				email:         'ada@example.com'
				name:          'Ada Lovelace'
				salt:          salt
				password_hash: hash_password(salt, 'analytical-engine')
			}
		}
	}
	app := vix.new(state)
	app.configure(
		env:      .dev
		base_url: 'http://127.0.0.1:8080'
	)
	app.use(session.new(session.CookieStore.new(secret: session_secret())!, secure: false))
	app.use(csrf.new())
	// The loader captures the state, so the middleware can resolve a session id
	// without the handler passing anything: a lookup in a real application is the
	// same closure over a database handle.
	app.use(auth.new[User](fn [state] (id string) !&User {
		for _, user in state.users {
			if user.id == id {
				return &User{
					...user
				}
			}
		}
		return error('no user with id "${id}"')
	}))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', index)!
		r.get('/login', login_form)!
		r.post('/login', login_submit)!
		r.post('/logout', logout_submit)!
		r.get('/dashboard', dashboard, middleware: [auth.require[User]()])!
	})!
	return app
}

// index sends a visitor to the dashboard or the login form.
fn index(mut c vix.Ctx) ! {
	if _ := auth.id(c) {
		c.resp.redirect('/dashboard')!
		return
	}
	c.resp.redirect('/login')!
}

// login_form renders the form. The CSRF token is written into a hidden field, so the
// POST that follows carries the token the session holds.
fn login_form(mut c vix.Ctx) ! {
	if _ := auth.id(c) {
		c.resp.redirect('/dashboard')!
		return
	}
	c.resp.html('<!doctype html><html><body>
<form method="post" action="/login">
	<label>Email <input name="email" type="email"></label>
	<label>Password <input name="password" type="password"></label>
	<input type="hidden" name="_csrf_token" value="${csrf.token(c)}">
	<button type="submit">Log in</button>
</form>
</body></html>')
}

// login_submit reads the form, checks the password and records the user in the
// session. The CSRF middleware has already parsed the body, so `form` here is the
// cached parse and not a second read.
fn login_submit(mut c vix.Ctx) ! {
	form := c.req.form()!
	email := form.value('email') or { '' }
	password := form.value('password') or { '' }
	app := c.app[State]()
	user := app.users[email] or {
		return vix.fail(status: 401, code: 'bad_credentials', message: 'wrong email or password')
	}
	if !password_matches(user, password) {
		return vix.fail(status: 401, code: 'bad_credentials', message: 'wrong email or password')
	}
	auth.login(mut c, user.id)!
	c.resp.redirect('/dashboard')!
}

// logout_submit drops the user and rotates the session, so the cookie the client
// held before is not the one it holds after.
fn logout_submit(mut c vix.Ctx) ! {
	auth.logout(mut c)!
	c.resp.redirect('/login')!
}

// dashboard is the page behind a login. The guard is `auth.require[User]()`, installed
// on the route, so the handler can rely on `auth.user` being present; the `or` branch
// stays because V has no other way to unwrap the optional.
fn dashboard(mut c vix.Ctx) ! {
	user := auth.user[User](c) or {
		return vix.fail(status: 401, code: 'unauthorized', message: 'log in first')
	}
	c.resp.html('<!doctype html><html><body>
<h1>Hello, ${user.name}</h1>
<form method="post" action="/logout">
	<input type="hidden" name="_csrf_token" value="${csrf.token(c)}">
	<button type="submit">Log out</button>
</form>
</body></html>')
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
