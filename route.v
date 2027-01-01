module vix

import vix.url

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
		url.append_url_encoded(mut buf, url_param(key, params, s)!, s.kind == .wildcard)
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

// route_for returns the route-table row of the named route: method, full
// pattern including any group prefix, name and parameter flag. It is the
// startup lookup a document generator or a route listing uses; an unknown name
// is an error.
pub fn (r &Router) route_for[T](name T) !RouteInfo {
	key := route_key[T](name)
	idx := r.names[key] or { return error('route `${key}` is not registered') }
	if idx >= r.routes.len {
		return error('route `${key}` is not registered')
	}
	entry := r.routes[idx]
	return RouteInfo{
		method:     entry.method
		path:       entry.path
		name:       entry.name
		has_params: entry.has_params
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

// RouteInfo is one row of the route table: the method, the pattern as registered
// (a group prefix is already baked in), the name it can be looked up by (empty for
// an anonymous route) and whether the pattern carries a parameter. It is a copy of
// what the router stored, so a caller prints it, diffs it or feeds it to a document
// generator without reaching into the matcher.
pub struct RouteInfo {
pub:
	method     Method
	path       string
	name       string
	has_params bool
}

// str returns the row as one line: the method padded to seven characters, the
// pattern, and the name when the route has one.
//
//	GET     /users/{id}  users.Route.user
pub fn (r RouteInfo) str() string {
	mut out := '${r.method.str():-7} ${r.path}'
	if r.name != '' {
		out += '  ${r.name}'
	}
	return out
}

// route_table returns every registered route in registration order: the method, the
// pattern and the name. It is a startup read, the input of a route listing, a
// dev-mode 404 hint and a document generator, and it never touches the trie. A
// `Router` is a value, so a copy taken before a later registration reports the
// routes it actually has.
pub fn (r &Router) route_table() []RouteInfo {
	mut rows := []RouteInfo{cap: r.routes.len}
	for e in r.routes {
		rows << RouteInfo{
			method:     e.method
			path:       e.path
			name:       e.name
			has_params: e.has_params
		}
	}
	return rows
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
