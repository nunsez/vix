module trailing_slash

import vix
import vix.url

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
// in a slash should use `mode: .add` or leave the middleware out. The path is
// percent-decoded before the origin-form guard, so an encoded backslash or an
// encoded leading slash cannot turn `Location` into a network-path reference; a
// path that is not origin-form after decoding is left to the router.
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
			decoded := url.percent_decode_path(path) or {
				next(mut c)!
				return
			}
			if path.len > 1 && url.local_path(decoded) != none {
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

// redirect answers with the configured status and a `Location` carrying `target`
// and the raw query string, and no body.
fn redirect(mut c vix.Ctx, status int, target string) ! {
	query := c.req.query_string()
	location := if query != '' { '${target}?${query}' } else { target }
	c.resp.redirect_with(status, location)!
}
