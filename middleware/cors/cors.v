module cors

import vix

// CorsOpts configures the CORS middleware. Every field has a default, so `new()` is
// the common call and a caller names only the fields it changes.
@[params]
pub struct CorsOpts {
pub:
	// origins is the list of origins the middleware grants, such as
	// `https://app.example.com`. An origin is matched exactly, including its scheme
	// and port, and an unlisted one gets no CORS headers, so the browser hides the
	// response. A single `*` grants every origin; it cannot be mixed with explicit
	// origins or combined with `credentials`.
	origins []string = ['*']
	// methods is the list of methods a preflight may ask for. A preflight for a
	// method outside the list gets no CORS headers.
	methods []string = ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS']
	// headers is the list of request headers a preflight may ask for. An empty
	// list echoes whatever the client asked for, which is the convenient default
	// for an application that does not enumerate its headers.
	headers []string
	// expose_headers is the list of response headers a browser script may read
	// beyond the safelisted ones. It is written to a granted request only and is
	// empty by default.
	expose_headers []string
	// credentials allows a browser to send cookies and an `Authorization` header
	// across origins and to read a credentialed response. It writes
	// `Access-Control-Allow-Credentials: true` and forces the origin to be echoed
	// instead of `*`, which the specification forbids together with credentials.
	credentials bool
	// max_age is how long, in seconds, a browser may cache a granted preflight.
	// Zero omits the header, so the browser asks every time.
	max_age int = 600
}

// CorsConfig is the pre-joined form of the options. It is built once, so a request
// joins no list; the only string it copies is the origin it echoes.
struct CorsConfig {
	origins        []string
	wildcard       bool
	methods        []string
	allow_methods  string
	headers        []string
	allow_headers  string
	expose_headers string
	// vary_origin and vary_preflight are the `Vary` values of a grant and of a
	// preflight. They are built once, from `HeaderName`, so a request writes a
	// constant and the code spells no header name as a string.
	vary_origin    string
	vary_preflight string
	credentials    bool
	max_age        int
}

// new returns a middleware that grants cross-origin access according to `opts`.
//
// A request with an `Origin` header the middleware grants gets
// `Access-Control-Allow-Origin` on every answer, an error response included,
// because the header is committed before the handler runs. A preflight — an
// `OPTIONS` request that carries `Origin` and `Access-Control-Request-Method` — is
// answered by the middleware itself with `204`, before the router matches the path,
// so a preflight needs no `OPTIONS` route. A preflight for a method or a header the
// options do not grant is left to the router, which answers it without CORS headers
// and the browser refuses the request.
//
// Installed with `App.use`, the middleware sees every request, a 404 included;
// installed on a group, only the group's matched routes, so a preflight is not
// answered there. Install it before a middleware whose answers must be readable,
// because the chain runs in `App.use` order: an inner middleware that answers a
// request itself — a static mount, a rate limiter — short-circuits before this one
// and its response carries no grant. A granted preflight is answered here even when
// a route registered its own `OPTIONS` handler, because this middleware runs before
// the match.
//
//	app := vix.new(&State{})
//	app.use(cors.new(origins: ['https://app.example.com'], credentials: true))
pub fn new(opts CorsOpts) vix.Middleware {
	validate(opts)
	cfg := &CorsConfig{
		origins:        opts.origins
		wildcard:       opts.origins.len == 1 && opts.origins[0] == '*'
		methods:        opts.methods
		allow_methods:  opts.methods.join(', ')
		headers:        opts.headers
		allow_headers:  opts.headers.join(', ')
		expose_headers: opts.expose_headers.join(', ')
		vary_origin:    vix.HeaderName.origin.str()
		vary_preflight: '${vix.HeaderName.origin.str()}, ${vix.HeaderName.access_control_request_method.str()}, ${vix.HeaderName.access_control_request_headers.str()}'
		credentials:    opts.credentials
		max_age:        opts.max_age
	}
	return fn [cfg] (next vix.Handler) vix.Handler {
		return fn [cfg, next] (mut c vix.Ctx) ! {
			// `raw_header` borrows the adapter's block, so a granted request pays
			// no header materialization to read one name; the slices are used
			// before `next` and never retained.
			origin := c.req.raw_header(vix.HeaderName.origin.str())
			if origin.len == 0 || !cfg.allows_origin(origin) {
				return next(mut c)
			}
			if c.req.method() == .options {
				requested_method := c.req.raw_header(vix.HeaderName.access_control_request_method.str())
				if requested_method.len > 0 {
					if cfg.answer_preflight(mut c, origin, requested_method)! {
						return
					}
					return next(mut c)
				}
			}
			cfg.grant(mut c, origin)!
			next(mut c)!
		}
	}
}

// validate rejects a configuration that would produce an invalid or misleading
// response at startup, so a mistake is not a header the browser silently ignores.
fn validate(opts CorsOpts) {
	star := opts.origins.index('*') >= 0
	if star && opts.origins.len > 1 {
		panic('vix.middleware.cors: CorsOpts.origins mixes "*" with explicit origins')
	}
	if star && opts.credentials {
		panic('vix.middleware.cors: CorsOpts.credentials cannot be combined with the "*" origin; list the origins instead')
	}
	if opts.max_age < 0 {
		panic('vix.middleware.cors: CorsOpts.max_age ${opts.max_age} is negative')
	}
	// `*` is only a grant for origins; in a method or a header list it would never
	// match a requested value and the preflight would be refused for no visible
	// reason.
	if opts.methods.index('*') >= 0 {
		panic('vix.middleware.cors: CorsOpts.methods does not support "*"; list the methods')
	}
	if opts.headers.index('*') >= 0 {
		panic('vix.middleware.cors: CorsOpts.headers does not support "*"; leave it empty to echo the request')
	}
	check_values('origins', opts.origins)
	check_values('methods', opts.methods)
	check_values('headers', opts.headers)
	check_values('expose_headers', opts.expose_headers)
}

// check_values rejects an entry that would corrupt a response header. Every value
// the middleware writes comes from these lists, so a comma, a space or a control
// byte is a startup error and not a header split at the wrong place.
fn check_values(field string, values []string) {
	for value in values {
		if value == '' {
			panic('vix.middleware.cors: CorsOpts.${field} contains an empty value')
		}
		for ch in value {
			if ch <= 0x20 || ch >= 0x7F || ch == `,` {
				panic('vix.middleware.cors: CorsOpts.${field} value "${value}" is not a header token')
			}
		}
	}
}

// allows_origin reports whether the request origin is granted. The comparison is
// exact: a scheme or a port the configuration does not name is a different origin.
fn (cfg &CorsConfig) allows_origin(origin []u8) bool {
	if cfg.wildcard {
		return true
	}
	for allowed in cfg.origins {
		if bytes_eq_string(origin, allowed) {
			return true
		}
	}
	return false
}

// origin_value is the value of `Access-Control-Allow-Origin`: `*` when the grant is
// unconditional, and the request origin when the answer depends on it, which is the
// form credentials require. The echo is a temporary view of the request header; the
// caller passes it straight to `append_header`, which validates and copies it, so
// the view never outlives the call.
fn (cfg &CorsConfig) origin_value(origin []u8) string {
	if cfg.wildcard {
		return '*'
	}
	return borrowed_value(origin)
}

// borrowed_value returns raw as a temporary string view. A caller must pass it to
// an API that copies it before returning, never retain it.
fn borrowed_value(raw []u8) string {
	if raw.len == 0 {
		return ''
	}
	return unsafe { reuse_data_as_string(raw) }
}

// bytes_eq_string compares raw header bytes with a configured string without
// allocating. Header values are ASCII, so a byte comparison is exact.
fn bytes_eq_string(raw []u8, s string) bool {
	if raw.len != s.len {
		return false
	}
	for i in 0 .. raw.len {
		if raw[i] != s[i] {
			return false
		}
	}
	return true
}

// grant writes the headers of an actual, non-preflight request. The block is
// committed, so an error the handler returns keeps the CORS headers: a browser must
// be able to read a 404 or a 500, not only a success.
fn (cfg &CorsConfig) grant(mut c vix.Ctx, origin []u8) ! {
	c.resp.append_header(.access_control_allow_origin, cfg.origin_value(origin))!
	if !cfg.wildcard {
		// The answer names the request origin, so a cache must not serve it to
		// another one.
		c.resp.append_header(.vary, cfg.vary_origin)!
	}
	if cfg.credentials {
		c.resp.append_header(.access_control_allow_credentials, 'true')!
	}
	if cfg.expose_headers != '' {
		c.resp.append_header(.access_control_expose_headers, cfg.expose_headers)!
	}
	c.resp.commit()
}

// answer_preflight answers a granted preflight and reports whether it did. A
// preflight that asks for a method or a header the options do not grant is not
// answered here: the router answers it without CORS headers, so the browser refuses
// the request and the server says nothing it does not mean.
fn (cfg &CorsConfig) answer_preflight(mut c vix.Ctx, origin []u8, requested_method []u8) !bool {
	if !cfg.allows_method(requested_method) {
		return false
	}
	allow_headers := cfg.allow_headers_for(c.req.raw_header(vix.HeaderName.access_control_request_headers.str())) or {
		return false
	}
	c.resp.status = 204
	c.resp.append_header(.access_control_allow_origin, cfg.origin_value(origin))!
	// A preflight answer depends on all three request headers, so a cache must key
	// on them; the origin is listed even for `*` because the other two decide too.
	c.resp.append_header(.vary, cfg.vary_preflight)!
	c.resp.append_header(.access_control_allow_methods, cfg.allow_methods)!
	if allow_headers != '' {
		c.resp.append_header(.access_control_allow_headers, allow_headers)!
	}
	if cfg.max_age > 0 {
		c.resp.append_header(.access_control_max_age, '${cfg.max_age}')!
	}
	if cfg.credentials {
		c.resp.append_header(.access_control_allow_credentials, 'true')!
	}
	return true
}

// allows_method reports whether a preflight may ask for `method`. Methods are
// case-sensitive tokens, so the comparison is exact.
fn (cfg &CorsConfig) allows_method(method []u8) bool {
	for allowed in cfg.methods {
		if bytes_eq_string(method, allowed) {
			return true
		}
	}
	return false
}

// allow_headers_for returns the value of `Access-Control-Allow-Headers` for a
// request that asked for `requested`, and `none` when one of the asked headers is
// not configured. An empty `CorsOpts.headers` echoes the request value as a
// temporary view, which `answer_preflight` copies through `append_header`; the
// configured list is pre-joined.
fn (cfg &CorsConfig) allow_headers_for(requested []u8) ?string {
	if cfg.headers.len == 0 {
		return borrowed_value(requested)
	}
	mut i := 0
	for i < requested.len {
		mut end := i
		for end < requested.len && requested[end] != `,` {
			end++
		}
		mut start := i
		for start < end && (requested[start] == ` ` || requested[start] == `\t`) {
			start++
		}
		mut stop := end
		for stop > start && (requested[stop - 1] == ` ` || requested[stop - 1] == `\t`) {
			stop--
		}
		if stop > start && !cfg.allows_header(requested[start..stop]) {
			return none
		}
		i = end + 1
	}
	return cfg.allow_headers
}

// allows_header matches a requested header name case-insensitively, because a
// header name is not case-sensitive and a client may ask for `content-type`.
fn (cfg &CorsConfig) allows_header(name []u8) bool {
	for allowed in cfg.headers {
		if allowed.len == name.len {
			mut same := true
			for i in 0 .. allowed.len {
				mut a := allowed[i]
				mut b := name[i]
				if a >= `A` && a <= `Z` {
					a += 32
				}
				if b >= `A` && b <= `Z` {
					b += 32
				}
				if a != b {
					same = false
					break
				}
			}
			if same {
				return true
			}
		}
	}
	return false
}
