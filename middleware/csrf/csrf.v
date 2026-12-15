module csrf

import crypto.rand
import crypto.subtle
import encoding.base64
import strings
import vix
import vix.middleware.session

// session_key is the session entry the token is stored under. It is namespaced, so
// an application entry cannot collide with it by accident.
const session_key = 'vix.csrf'

// token_bytes is the entropy of one token. Sixteen bytes are 128 bits, which is what
// a value compared in constant time needs; the base64url form is 22 characters and
// fits a hidden field.
const token_bytes = 16

// Opts configures the middleware: where the token is read from and what a failure
// says.
@[params]
pub struct Opts {
pub:
	// header is the request header a client sends the token in. It is what a
	// `fetch` or an `XMLHttpRequest` uses.
	header string = 'X-CSRF-Token'
	// field is the form field a browser sends the token in, for a request that is
	// not an XHR.
	field string = '_csrf_token'
}

// new returns a middleware that rejects an unsafe request without the session's
// token: a POST, PUT, PATCH or DELETE must carry it in the configured header or, for
// a form body, in the configured field. A safe method — GET, HEAD, OPTIONS — passes
// without one.
//
// The token belongs to the session, so `session.new` has to be in the chain before
// this middleware; a chain without it answers with an error that names the missing
// middleware instead of passing every request. The token is created on demand by
// `token`, which a handler that renders a form calls, so a client that never sees a
// form carries no token.
//
// A form body is parsed by the middleware, and the parse is cached on the request, so
// a handler that reads the same form pays for it once. A body that is not a form is
// not read: an API client sends the header.
//
//	app.use(session.new(store))
//	app.use(csrf.new())
pub fn new(opts Opts) vix.Middleware {
	check_name(opts.header)
	check_name(opts.field)
	return fn [opts] (next vix.Handler) vix.Handler {
		return fn [opts, next] (mut c vix.Ctx) ! {
			if is_safe(c.req.method()) {
				next(mut c)!
				return
			}
			s := session.current(c) or {
				return error('vix.middleware.csrf: no session in the request; install session.new before csrf.new')
			}
			expected := s.get(session_key) or {
				return vix.fail(
					status:  403
					code:    'csrf'
					message: 'the session carries no csrf token'
				)
			}
			sent := sent_token(mut c, opts)
			if sent == '' {
				return vix.fail(
					status:  403
					code:    'csrf'
					message: 'the request carries no csrf token; send it in the ${opts.header} header or the ${opts.field} form field'
				)
			}
			if subtle.constant_time_compare(sent.bytes(), expected.bytes()) != 1 {
				return vix.fail(
					status:  403
					code:    'csrf'
					message: 'the csrf token does not match the session'
				)
			}
			next(mut c)!
		}
	}
}

// token returns the token of the request's session, creating it when the session has
// none. A handler that renders a form writes it into a hidden field and a client that
// posts JSON sends it in the header:
//
//	<input type="hidden" name="_csrf_token" value="${csrf.token(c)}">
//
// It returns `''` when the session middleware is not in the chain, so a template never
// fails on a missing middleware; the request itself is rejected by the middleware, not
// by the renderer.
pub fn token(c &vix.Ctx) string {
	mut s := session.current(c) or { return '' }
	if existing := s.get(session_key) {
		return existing
	}
	value := new_token()
	s.set(session_key, value)
	return value
}

// rotate drops the token of the request's session, so the next `token` mints a new
// one. A login calls it — `auth.login` does — because a token handed to a client
// before the login is not a token for the session that exists after it. A request
// with no session does nothing.
pub fn rotate(c &vix.Ctx) {
	mut s := session.current(c) or { return }
	s.delete(session_key)
}

// sent_token returns the token the request carries, or `''`. The header wins over the
// form field, so a client that sends both is judged by the header.
//
// A form body is parsed only when the content type says it is one, because the body is
// read once: reading it here for a request that is not a form would take it from the
// handler.
fn sent_token(mut c vix.Ctx, opts Opts) string {
	from_header := c.req.header_custom(opts.header)
	if from_header != '' {
		return from_header
	}
	if !is_form(c.req.header(.content_type)) {
		return ''
	}
	form := c.req.form() or { return '' }
	return form.value(opts.field) or { '' }
}

// is_safe reports whether `method` is one the browser cannot use to change state, and
// therefore needs no token.
fn is_safe(method vix.Method) bool {
	return method == .get || method == .head || method == .options
}

// is_form reports whether a `Content-Type` value carries a form. It matches the
// media type up to `;`, ignoring ASCII case and trailing whitespace, the same way
// the form parser does.
fn is_form(content_type string) bool {
	mut end := content_type.len
	semi := content_type.index_u8(`;`)
	if semi >= 0 {
		end = semi
	}
	for end > 0 && (content_type[end - 1] == ` ` || content_type[end - 1] == `\t`) {
		end--
	}
	value := content_type[..end]
	return media_is(value, 'application/x-www-form-urlencoded')
		|| media_is(value, 'multipart/form-data')
}

fn media_is(value string, media string) bool {
	return value.len == media.len && strings.equal_fold(value, media)
}

// new_token returns a fresh token. A token that cannot be generated is a panic, not a
// silent empty string: a CSRF token from a broken random source is worse than a
// server that does not start.
fn new_token() string {
	bytes := rand.bytes(token_bytes) or {
		panic('vix.middleware.csrf: no system entropy for a token: ${err.msg()}')
	}
	return base64.url_encode(bytes)
}

// check_name rejects a header or field name the middleware cannot use, at startup.
fn check_name(name string) {
	if name == '' {
		panic('vix.middleware.csrf: a header or field name must not be empty')
	}
	for b in name {
		if b <= 0x20 || b >= 0x7f {
			panic('vix.middleware.csrf: "${name}" is not a usable header or field name')
		}
	}
}
