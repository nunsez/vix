module session

import vix

// state_key is the request-state key the session is stored under. It is namespaced,
// so a middleware of an application cannot collide with it by accident.
const state_key = 'vix.session'

// Opts configures the middleware: the name of the cookie and the attributes it is
// written with.
//
// `secure` defaults to `true`, because a session cookie without it travels over
// plain HTTP: a development server on `http://localhost` needs `secure: false`, and
// so does a deployment that terminates TLS at a proxy and speaks HTTP to the
// application only if the proxy rewrites the cookie. `http_only` and `same_site`
// default to the values a session needs.
@[params]
pub struct Opts {
pub:
	name      string = 'vix_session'
	path      string = '/'
	domain    string
	secure    bool         = true
	http_only bool         = true
	same_site vix.SameSite = .lax
	max_age   int
}

// Session is the data one client carries between requests. It is created by the
// middleware and reached through `current`, never constructed by a handler.
//
// The value lives in the request state, so it dies with the request: the middleware
// saves it after the handler returns and the store decides what the response
// carries. A handler that changes nothing writes no cookie.
pub struct Session {
mut:
	// raw is the cookie value the request arrived with, empty for a new session.
	raw string
	// data is an ordered list of entries, so a lookup allocates nothing.
	data []Entry
	// dirty records that a handler changed the data, so the middleware saves it.
	dirty bool
	// rotated records that the identity has to change, which a login asks for.
	rotated bool
}

// new returns a middleware that loads the session from the request cookie, hands it
// to the handler through `current` and saves it back when the handler changed it.
//
// A cookie that the store does not accept — a forged signature, an expired entry, an
// unknown id — starts a new session instead of failing the request: the client's
// stale cookie is not the client's fault. A handler that changes nothing writes no
// cookie, so a visitor who never logs in carries none. A response that depends on the
// session carries `Vary: Cookie`, so a shared cache keeps it away from a client with
// another one.
//
// The cookie is written after the handler returns, so a session that changes during a
// request that fails is not saved: the error renderer replaces the response and the
// store is not written. A change that must survive a failure belongs in the response,
// not in the session.
//
//	store := session.CookieStore.new(secret: os.getenv('SESSION_SECRET'))!
//	app.use(session.new(store))
pub fn new(store Store, opts Opts) vix.Middleware {
	check_name(opts.name)
	cookie := vix.CookieOpts{
		path:      opts.path
		domain:    opts.domain
		max_age:   opts.max_age
		secure:    opts.secure
		http_only: opts.http_only
		same_site: opts.same_site
	}
	return fn [store, opts, cookie] (next vix.Handler) vix.Handler {
		return fn [store, opts, cookie, next] (mut c vix.Ctx) ! {
			raw := c.req.cookie(opts.name)
			mut previous := raw
			mut data := []Entry{}
			if raw != '' {
				data = store.load(raw) or {
					// A cookie the store rejects starts a new session, not a session
					// under the client-chosen value: saving with `previous` would
					// let a forged or expired id become the new identity.
					previous = ''
					[]Entry{}
				}
			}
			sess := &Session{
				raw:  previous
				data: data
			}
			c.req.set(state_key, sess)
			next(mut c)!
			sets_cookie := sess.dirty || sess.rotated
			if sets_cookie {
				value := store.save(previous, sess.data, sess.rotated)!
				c.resp.set_cookie(opts.name, value, cookie)!
			}
			if raw != '' || sets_cookie {
				// The response depends on the session — either on the one the request
				// carried or on the one it just started — so a shared cache must not
				// hand it to a client that carries another one.
				c.resp.append_header(.vary, 'Cookie') or {}
			}
		}
	}
}

// current returns the session of the request. It is an error when the middleware is
// not in the chain, so a route that needs a session cannot silently run without one.
//
//	mut s := session.current(c)!
//	s.set('user_id', '42')
pub fn current(c &vix.Ctx) !&Session {
	return c.req.get[Session](state_key)
}

// get returns the value stored under `key`, or `none`. A missing key and a key whose
// value is an empty string are different answers, the same rule `Form.value`
// follows.
pub fn (s &Session) get(key string) ?string {
	for e in s.data {
		if e.key == key {
			return e.value
		}
	}
	return none
}

// get_or returns the value stored under `key`, or `fallback` when it is absent.
pub fn (s &Session) get_or(key string, fallback string) string {
	return s.get(key) or { fallback }
}

// set stores `value` under `key`, replacing a previous value in place.
pub fn (mut s Session) set(key string, value string) {
	for i, e in s.data {
		if e.key == key {
			if e.value != value {
				s.data[i] = Entry{
					key:   key
					value: value
				}
				s.dirty = true
			}
			return
		}
	}
	s.data << Entry{
		key:   key
		value: value
	}
	s.dirty = true
}

// delete removes `key`. Removing a key that is absent changes nothing, so it does
// not make the middleware write a cookie.
pub fn (mut s Session) delete(key string) {
	mut kept := 0
	for e in s.data {
		if e.key == key {
			continue
		}
		s.data[kept] = e
		kept++
	}
	if kept != s.data.len {
		s.data = s.data[..kept]
		s.dirty = true
	}
}

// clear drops every entry. The identity stays, so a client keeps the session it had
// and only its contents are gone; a logout calls `rotate` as well.
pub fn (mut s Session) clear() {
	if s.data.len == 0 {
		return
	}
	s.data = []Entry{}
	s.dirty = true
}

// rotate asks the store for a new identity. A login calls it, so a session id that
// was handed to the client before authentication cannot be reused after it.
pub fn (mut s Session) rotate() {
	s.rotated = true
}

// is_new reports whether the request arrived without a session. A handler uses it to
// tell a first visit from a returning one.
pub fn (s &Session) is_new() bool {
	return s.raw == ''
}

// check_name rejects a cookie name that cannot be written at startup, so a
// misconfiguration is not a session that silently never works.
fn check_name(name string) {
	if name == '' {
		panic('vix.middleware.session: Opts.name must not be empty')
	}
	for b in name {
		if (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`) {
			continue
		}
		if "!#$%&'*+-.^_`|~".contains_u8(b) {
			continue
		}
		panic('vix.middleware.session: Opts.name "${name}" is not an HTTP cookie name')
	}
}
