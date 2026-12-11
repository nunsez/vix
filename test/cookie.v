module test

import strconv
import time
import vix

// Cookie is one parsed `Set-Cookie` value. `max_age` follows the browser rule:
// zero means the attribute was absent (a session cookie), a negative value means
// the cookie is deleted, and a positive value is its lifetime in seconds.
// `expires` is the zero `time.Time` when the attribute was absent or malformed.
pub struct Cookie {
pub mut:
	name      string
	value     string
	path      string
	domain    string
	max_age   int
	expires   time.Time
	secure    bool
	http_only bool
	same_site string
	raw       string
}

// cookies parses every `Set-Cookie` value of the response. A malformed value is
// skipped, so one bad header does not hide the cookies beside it.
pub fn (r &TestResponse) cookies() []Cookie {
	mut cookies := []Cookie{}
	for line in vix.header_values(r.headers, vix.HeaderName.set_cookie.str()) {
		if cookie := parse_set_cookie(line) {
			cookies << cookie
		}
	}
	return cookies
}

// cookie_jar enables or disables the cookie jar of the client. The jar is off by
// default, so a test that never enables it keeps the one-request `cookie` call
// semantics. Disabling the jar drops every cookie it holds.
//
// With the jar on, a `Set-Cookie` from one response is sent with the next request
// whose path matches the cookie's `Path`; `Max-Age` and `Expires` delete or expire
// it. `Domain` and `Secure` are recorded but not used for matching, because the
// in-process client has no host and no scheme.
pub fn (mut c Client) cookie_jar(enable bool) &Client {
	c.jar_enabled = enable
	if !enable {
		c.jar.clear()
	}
	return c
}

// set_cookie stores a cookie in the jar, as if a response had set it, so a test
// can start a client that is already logged in. It turns the jar on: a seeded
// cookie that is never sent is the failure this method exists to prevent. The
// rules are the ones a response follows — a path of `''` becomes `/`, a positive
// `max_age` becomes an expiry and a negative one removes a matching cookie.
//
//	c.set_cookie('sid', token, vix.CookieOpts{})
//	c.get('/dashboard')
pub fn (mut c Client) set_cookie(name string, value string, opts vix.CookieOpts) &Client {
	c.jar_enabled = true
	c.store_cookie(Cookie{
		name:      name
		value:     value
		path:      opts.path
		domain:    opts.domain
		max_age:   opts.max_age
		secure:    opts.secure
		http_only: opts.http_only
		same_site: opts.same_site.header_value()
	}, '/')
	return c
}

// clear_cookies drops every cookie the client holds: the jar and the one-request
// cookies set with `cookie`. It is the reset a test calls between users.
pub fn (mut c Client) clear_cookies() {
	c.cookies.clear()
	c.jar.clear()
}

// add_jar_cookies appends the cookies that match `path` to the one-request cookie
// list. An explicit `cookie` of the same name wins, so a test can override a jar
// value for one request without changing the jar.
fn (mut c Client) add_jar_cookies(path string) {
	now := time.now()
	c.jar = c.jar.filter(it.expires.is_zero() || it.expires >= now)
	for cookie in c.jar {
		if !cookie_path_matches(path, cookie.path) {
			continue
		}
		if c.has_explicit_cookie(cookie.name) {
			continue
		}
		c.cookies << '${cookie.name}=${cookie.value}'
	}
}

// has_explicit_cookie reports whether a one-request cookie already carries
// `name`.
fn (c &Client) has_explicit_cookie(name string) bool {
	for entry in c.cookies {
		if entry.all_before('=').trim_space() == name {
			return true
		}
	}
	return false
}

// store_response_cookies updates the jar from the response headers. A cookie with
// no path gets the default path of `request_path`, as a browser would assign it.
fn (mut c Client) store_response_cookies(headers []u8, request_path string) {
	if !c.jar_enabled {
		return
	}
	for line in vix.header_values(headers, vix.HeaderName.set_cookie.str()) {
		cookie := parse_set_cookie(line) or { continue }
		c.store_cookie(cookie, request_path)
	}
}

// store_cookie replaces the jar entry with the same name, path and domain, or
// removes it when the cookie is a deletion.
fn (mut c Client) store_cookie(cookie Cookie, request_path string) {
	mut stored := cookie
	if stored.path == '' || !stored.path.starts_with('/') {
		stored.path = default_cookie_path(request_path)
	}
	now := time.now()
	if stored.max_age > 0 {
		stored.expires = now.add_seconds(stored.max_age)
	}
	deleted := stored.max_age < 0 || (!stored.expires.is_zero() && stored.expires < now)
	c.jar = c.jar.filter(!(it.name == stored.name && it.path == stored.path
		&& it.domain == stored.domain))
	if !deleted {
		c.jar << stored
	}
}

// parse_set_cookie parses one `Set-Cookie` value. A value without a name or
// without `=` is refused; an unknown attribute is ignored.
fn parse_set_cookie(line string) ?Cookie {
	parts := line.split(';')
	if parts.len == 0 {
		return none
	}
	pair := parts[0].trim_space()
	eq := pair.index('=') or { return none }
	name := pair[..eq].trim_space()
	if name == '' {
		return none
	}
	mut cookie := Cookie{
		name:  name
		value: pair[eq + 1..].trim_space()
		raw:   line
	}
	for i in 1 .. parts.len {
		attr := parts[i].trim_space()
		if attr == '' {
			continue
		}
		at := attr.index('=') or { attr.len }
		key := attr[..at].trim_space().to_lower()
		value := if at < attr.len { attr[at + 1..].trim_space() } else { '' }
		match key {
			'path' {
				cookie.path = value
			}
			'domain' {
				cookie.domain = value
			}
			'max-age' {
				if secs := strconv.parse_int(value, 10, 32) {
					cookie.max_age = if secs > 0 { int(secs) } else { -1 }
				}
			}
			'expires' {
				if expires := time.parse_http_header_string(value) {
					cookie.expires = expires
				}
			}
			'secure' {
				cookie.secure = true
			}
			'httponly' {
				cookie.http_only = true
			}
			'samesite' {
				cookie.same_site = value.to_lower()
			}
			else {}
		}
	}
	return cookie
}

// default_cookie_path is the directory of the request path, which is what a
// browser assigns to a cookie that carries no `Path` attribute.
fn default_cookie_path(request_path string) string {
	at := request_path.last_index('/') or { return '/' }
	if at == 0 {
		return '/'
	}
	return request_path[..at]
}

// cookie_path_matches reports whether a request path is inside a cookie's path.
fn cookie_path_matches(request_path string, cookie_path string) bool {
	path := if cookie_path == '' { '/' } else { cookie_path }
	if request_path == path {
		return true
	}
	if path == '/' {
		return true
	}
	if path.ends_with('/') {
		return request_path.starts_with(path)
	}
	return request_path.len > path.len && request_path.starts_with(path)
		&& request_path[path.len] == `/`
}
