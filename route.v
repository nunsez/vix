module vix

import strings

// url_for returns the absolute path of the route registered under `name`, with
// every `{param}` and `{*rest}` placeholder filled from `params`. `name` is
// either a member of a route-name enum or a string name given at registration.
//
// Values are percent-encoded, so a value containing `/`, `?` or `#` stays inside
// its own segment; a wildcard value keeps its slashes. An unknown name or a
// missing parameter is an error, never a path with an empty segment.
pub fn (r &Router) url_for[T](name T, params map[string]string) !string {
	key := route_key[T](name)
	idx := r.names[key] or { return error('route `${key}` is not registered') }
	segments := r.routes[idx].path.split('/')
	mut sb := strings.Builder{}
	for i, segment in segments {
		if i > 0 {
			sb.write_u8(`/`)
		}
		if segment.len < 2 || segment[0] != `{` || segment[segment.len - 1] != `}` {
			sb.write_string(segment)
			continue
		}
		inner := segment[1..segment.len - 1]
		if inner.len > 1 && inner[0] == `*` {
			value := params[inner[1..]] or {
				return error('route `${key}` needs the wildcard parameter `${inner[1..]}`')
			}
			write_url_encoded(mut sb, value, true)
		} else {
			value := params[inner] or {
				return error('route `${key}` needs the parameter `${inner}`')
			}
			write_url_encoded(mut sb, value, false)
		}
	}
	return sb.str()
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
// It is reachable only through the generic `url_for`, so an application that
// never calls `url_for` leaves it uninstantiated and the compiler reports it as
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

// write_url_encoded appends `value` percent-encoded, leaving only the characters
// RFC 3986 calls unreserved. `keep_slash` leaves `/` literal, which is what a
// wildcard value needs to span several segments.
fn write_url_encoded(mut sb strings.Builder, value string, keep_slash bool) {
	for i in 0 .. value.len {
		b := value[i]
		if is_url_unreserved(b) || (keep_slash && b == `/`) {
			sb.write_u8(b)
			continue
		}
		sb.write_u8(`%`)
		sb.write_u8(hex_digit(b >> 4))
		sb.write_u8(hex_digit(b & 0x0f))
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
