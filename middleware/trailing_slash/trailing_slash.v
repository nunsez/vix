module trailing_slash

import vix

// TrailingSlashMode selects the canonical form the middleware redirects to.
pub enum TrailingSlashMode {
	// remove strips trailing slashes: `/users/` becomes `/users`.
	remove
	// add appends a trailing slash: `/users` becomes `/users/`.
	add
}

// TrailingSlashOpts configures the trailing-slash middleware. Every field has a
// default, so `new()` is the common call.
@[params]
pub struct TrailingSlashOpts {
pub:
	// mode is the canonical form. `remove` is the default, matching the router's
	// ordinary route spelling.
	mode TrailingSlashMode = .remove
	// status is the redirect status. `308` is the default because it preserves
	// the method and body of a POST or PUT; `301`, `302` and `307` are accepted.
	status int = 308
}

// new returns a middleware that redirects a path with the wrong trailing slash to
// its canonical form, preserving the query string. The root path `/` is never
// redirected. The default removes trailing slashes with a `308`, so `/users/`
// answers with `Location: /users` before the router matches; `mode: .add` does
// the opposite for an application whose routes end with a slash.
//
// Install it with `App.use`, so it sees the request before the router matches.
// On a group it would run only after a route has already matched, too late to
// normalize the path. The middleware normalizes every origin-form path it covers,
// including one no route handles, so an application that registers a route ending
// in a slash should use `mode: .add` or leave the middleware out. A path that is
// not origin-form — it does not start with a single `/`, or it contains a
// backslash — is left to the router, so a redirect never emits a network-path
// `Location`.
//
//	app := vix.new(&State{})
//	app.use(trailing_slash.new())
pub fn new(opts TrailingSlashOpts) vix.Middleware {
	if opts.status != 301 && opts.status != 302 && opts.status != 307 && opts.status != 308 {
		panic('vix.middleware.trailing_slash: TrailingSlashOpts.status must be 301, 302, 307 or 308, got ${opts.status}')
	}
	mode := opts.mode
	status := opts.status
	return vix.middleware(fn [mode, status] (next vix.Handler) vix.Handler {
		return fn [mode, status, next] (mut c vix.Ctx) ! {
			path := c.req.path()
			if path.len > 1 && is_origin_form(path) {
				match mode {
					.remove {
						mut end := path.len
						for end > 1 && path[end - 1] == `/` {
							end--
						}
						if end != path.len {
							redirect(mut c, status, path[..end])!
							return
						}
					}
					.add {
						if path[path.len - 1] != `/` {
							redirect(mut c, status, path + '/')!
							return
						}
					}
				}
			}
			next(mut c)!
		}
	})
}

// is_origin_form reports whether `path` can be copied into a `Location` without
// turning into a network-path reference or a backslash-normalized authority: it
// starts with one `/`, not two, and contains no control byte or backslash.
fn is_origin_form(path string) bool {
	if path == '' || path[0] != `/` {
		return false
	}
	if path.len > 1 && path[1] == `/` {
		return false
	}
	for ch in path {
		if ch < 0x20 || ch == 0x7f || ch == `\\` {
			return false
		}
	}
	return true
}

// redirect answers with the configured status and a `Location` carrying `target`
// and the raw query string, and no body.
fn redirect(mut c vix.Ctx, status int, target string) ! {
	query := c.req.query_string()
	location := if query != '' { '${target}?${query}' } else { target }
	c.resp.status = status
	c.resp.body = vix.Text{}
	c.resp.content_type = ''
	c.resp.append_header(.location, location)!
}
