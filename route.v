module vix

// path_for returns the absolute path of the route registered under `name`, with
// every `{param}` and `{*rest}` placeholder filled from `params`. `name` is
// either a member of a route-name enum or a string name given at registration.
//
// The path is assembled from the segments parsed at registration, so the pattern
// grammar has one implementation. Values are percent-encoded, so a value
// containing `/`, `?` or `#` stays inside its own segment; a wildcard value keeps
// its slashes. An unknown name or a missing parameter is an error, never a path
// with an empty segment.
//
// A `Router` is a value: a copy taken before the last registration sees a name
// index that is longer than its own route list. That is an error too, not a
// panic.
pub fn (r &Router) path_for[T](name T, params map[string]string) !string {
	key := route_key[T](name)
	idx := r.names[key] or { return error('route `${key}` is not registered') }
	if idx >= r.routes.len {
		return error('route `${key}` is not registered')
	}
	entry := &r.routes[idx]
	// One buffer sized for the pattern and the worst case of every value, so the
	// assembly below never reallocates.
	mut need := entry.path.len
	for s in entry.segments {
		if s.kind != .static {
			need += url_param(key, params, s)!.len * 3
		}
	}
	mut buf := []u8{cap: need + 1}
	for s in entry.segments {
		buf << `/`
		if s.kind == .static {
			buf << s.text.bytes()
			continue
		}
		append_url_encoded(mut buf, url_param(key, params, s)!, s.kind == .wildcard)
	}
	return buf.bytestr()
}

// url_param returns the value `params` holds for `s`, or the error a missing one
// produces. The message names the route, the kind of segment and the parameter.
fn url_param(key string, params map[string]string, s Segment) !string {
	return params[s.name] or {
		label := if s.kind == .wildcard { 'wildcard parameter' } else { 'parameter' }
		return error('route `${key}` needs the ${label} `${s.name}`')
	}
}

// path_for returns the path of the named route from inside a handler, so a named
// function needs no captured `App`:
//
//	fn show(mut c vix.Ctx) ! {
//		c.resp.redirect(c.path_for(Route.users, {})!)!
//	}
pub fn (c &Ctx) path_for[T](name T, params map[string]string) !string {
	if isnil(c.req.app_ptr) {
		return error('vix: path_for called on a context with no app; the context must come from vix.new(app)')
	}
	return c.req.app_ptr.path_for(name, params)
}

// url_for returns the absolute URL of the named route from inside a handler: the
// configured base URL followed by `path_for`. It needs `Options.base_url` and is
// an error without it.
pub fn (c &Ctx) url_for[T](name T, params map[string]string) !string {
	if isnil(c.req.app_ptr) {
		return error('vix: url_for called on a context with no app; the context must come from vix.new(app)')
	}
	return c.req.app_ptr.url_for(name, params)
}

// route_names returns every registered route name in sorted order. An anonymous
// route has no name and is not listed. An enum name is namespaced by the module
// that declares the enum (`users.Route.user`), except for the `main` module,
// whose prefix V strips (`Route.user`).
pub fn (r &Router) route_names() []string {
	mut names := []string{cap: r.names.len}
	for name, _ in r.names {
		names << name
	}
	names.sort()
	return names
}

// check_names reports every member of a route-name enum that has no registered
// route. It is meant for startup: a route that was renamed or dropped becomes a
// failed boot that names the member instead of a 404 in production.
pub fn (r &Router) check_names[T]() !void {
	$if T is string {
		return error('check_names takes a route-name enum, not a string')
	} $else {
		mut missing := []string{}
		$for e in T.values {
			key := '${typeof[T]().name}.${e.name}'
			if key !in r.names {
				missing << key
			}
		}
		if missing.len > 0 {
			return error('no route registered for ${missing.join(', ')}')
		}
	}
}

// route_key returns the name a registration target is stored under. An enum
// member is namespaced by its type, so two modules can both declare `user`.
//
// It is reachable only through the generic `path_for`, so an application that
// never calls `path_for` leaves it uninstantiated and the compiler reports it as
// an unused function. `@[markused]` keeps that notice out of a user's build; the
// attribute has no runtime effect.
@[markused]
fn route_key[T](name T) string {
	$if T is string {
		return name
	} $else {
		return '${typeof[T]().name}.${name.str()}'
	}
}

// append_url_encoded appends `value` percent-encoded, leaving only the
// characters RFC 3986 calls unreserved. `keep_slash` leaves `/` literal, which is
// what a wildcard value needs to span several segments.
fn append_url_encoded(mut buf []u8, value string, keep_slash bool) {
	for i in 0 .. value.len {
		b := value[i]
		if is_url_unreserved(b) || (keep_slash && b == `/`) {
			buf << b
			continue
		}
		buf << `%`
		buf << hex_digit(b >> 4)
		buf << hex_digit(b & 0x0f)
	}
}

// is_url_unreserved reports whether `b` may appear literally in a path segment.
fn is_url_unreserved(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`)
		|| b == `-` || b == `.` || b == `_` || b == `~`
}

// hex_digit returns the uppercase hex digit for the low nibble of `n`.
// Uppercase is what RFC 3986 prefers for a percent escape.
fn hex_digit(n u8) u8 {
	return if n < 10 { `0` + n } else { `A` + n - 10 }
}
