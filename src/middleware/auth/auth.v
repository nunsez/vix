module auth

import vix
import vix.middleware.csrf
import vix.middleware.session

// session_key is the session entry the user id is stored under.
const session_key = 'vix.auth.user_id'

// state_key is the request-state key the loaded user is stored under.
const state_key = 'vix.auth.user'

// login records `user_id` in the session, rotates the identity and drops the CSRF
// token, so a session and a token that were handed to the client before
// authentication cannot be reused after it.
//
// The session middleware has to be in the chain: without it this is an error and not a
// silent no-op.
//
//	auth.login(mut c, user.id)!
pub fn login(mut c vix.Ctx, user_id string) ! {
	if user_id == '' {
		return error('vix.middleware.auth: login needs a user id, got an empty string')
	}
	mut s := session.current(c)!
	s.set(session_key, user_id)
	s.rotate()
	// A token handed to the client before the login is not a token for the session
	// that exists after it.
	csrf.rotate(c)
}

// logout drops the user id, rotates the identity and drops the CSRF token, so the
// session and token a client holds after a logout are not the ones it held before.
pub fn logout(mut c vix.Ctx) ! {
	mut s := session.current(c)!
	s.delete(session_key)
	s.rotate()
	csrf.rotate(c)
}

// id returns the user id the session carries, or `none` for an anonymous request. It
// reads the session and not the loaded user, so it answers before the middleware of
// `new` has run.
pub fn id(c &vix.Ctx) ?string {
	s := session.current(c) or { return none }
	if id := s.get(session_key) {
		return id
	}
	return none
}

// new returns a middleware that loads the user behind the session's id and stores it
// on the request, so a handler reads it with `user[T]` and a route that needs a login
// is guarded by `require[T]`.
//
// The loader is called once per request that carries a session id. An error from it —
// a user that was deleted, a store that is unavailable — leaves the request
// anonymous, logs the error and does not touch the session: a transient failure must
// not log the client out, and a stale id must not take the process down.
//
//	app.use(auth.new[User](fn (id string) !&User {
//		return db.find_user(id)!
//	}))
pub fn new[T](loader fn (id string) !&T) vix.Middleware {
	return vix.middleware(fn [loader] [T](next vix.Handler) vix.Handler {
		return fn [loader, next] [T](mut c vix.Ctx) ! {
			if user_id := id(c) {
				user := loader(user_id) or {
					eprintln('vix.middleware.auth: no user for session id "${user_id}": ${err.msg()}')
					next(mut c)!
					return
				}
				put_user[T](mut c, user)
			}
			next(mut c)!
		}
	})
}

// require returns a middleware that answers a 401 `unauthorized` when the request has
// no loaded user. It is installed on a group or on the application, after `new[T]`.
//
//	app.group('/admin', fn [users] (mut g vix.Group) ! {
//		g.use(auth.require[User]())
//		g.get('/users', users.index)!
//	})!
pub fn require[T]() vix.Middleware {
	return vix.middleware(fn (next vix.Handler) vix.Handler {
		return fn [next] (mut c vix.Ctx) ! {
			if _ := user[T](c) {
				next(mut c)!
				return
			}
			return vix.fail(status: 401, code: 'unauthorized', message: 'this route needs a login')
		}
	})
}

// user returns the user the middleware loaded, or `none` for an anonymous request. A
// handler behind `require[T]` can rely on it; any other handler must handle `none`.
pub fn user[T](c &vix.Ctx) ?&T {
	return c.req.get_opt[T](state_key)
}

// put_user stores the loaded user on the request. It exists as a function because the
// closure that calls it is not generic: `T` is bound here, at the call the generic
// `new` made.
fn put_user[T](mut c vix.Ctx, user &T) {
	c.req.set(state_key, user)
}
