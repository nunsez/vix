module security_headers

import vix

// SecurityHeadersOpts configures the security headers middleware. Every field
// has a default, so `new()` is the common call and a caller names only the
// fields it changes. An empty string disables an opt-in header; the boolean
// defaults can be turned off by setting the field to `false`.
@[params]
pub struct SecurityHeadersOpts {
pub:
	// content_type_options adds `X-Content-Type-Options: nosniff`, which stops a
	// browser from guessing a type the response did not declare.
	content_type_options bool = true
	// frame_options is the `X-Frame-Options` value. `DENY` refuses framing; an
	// empty string omits the header, for an application that uses
	// `content_security_policy` with `frame-ancestors` instead.
	frame_options string = 'DENY'
	// referrer_policy is the `Referrer-Policy` value. The default sends only the
	// origin to another site; an empty string omits the header.
	referrer_policy string = 'strict-origin-when-cross-origin'
	// content_security_policy is the `Content-Security-Policy` value. It is
	// site-specific, so it is opt-in and empty by default.
	content_security_policy string
	// permissions_policy is the `Permissions-Policy` value. It is opt-in and
	// empty by default.
	permissions_policy string
	// hsts_max_age is the `Strict-Transport-Security` max-age in seconds. Zero
	// omits the header; a positive value adds it.
	hsts_max_age int
	// hsts_include_subdomains adds `includeSubDomains` to the HSTS header. It
	// requires a positive `hsts_max_age`.
	hsts_include_subdomains bool
	// hsts_preload adds `preload` to the HSTS header. It requires a positive
	// `hsts_max_age`.
	hsts_preload bool
}

// SecurityHeader is one pre-validated response header the middleware writes.
struct SecurityHeader {
	name  vix.HeaderName
	value string
}

// new returns a middleware that writes the configured security headers on every
// response it covers, before the handler runs, so a handler error and a 404 keep
// them as well.
//
// The defaults are the headers that are safe for any application:
// `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` and
// `Referrer-Policy: strict-origin-when-cross-origin`. Content-Security-Policy,
// Permissions-Policy and Strict-Transport-Security are site-specific and stay off
// until configured. HSTS belongs on a TLS deployment only; a plain HTTP server
// ignores the header, but setting it there is a configuration mistake rather than
// a protection.
//
// Installed with `App.use`, the middleware covers every request, a 404 included;
// installed on a group, only the group's matched routes. A malformed value with a
// control byte is rejected at startup instead of corrupting a response header.
//
//	app := vix.new(&State{})
//	app.use(security_headers.new(
//		content_security_policy: "default-src 'self'"
//		hsts_max_age:             31536000
//		hsts_include_subdomains:  true
//	))
pub fn new(opts SecurityHeadersOpts) vix.Middleware {
	validate(opts)
	mut headers := []SecurityHeader{}
	if opts.content_type_options {
		headers << SecurityHeader{
			name:  .x_content_type_options
			value: 'nosniff'
		}
	}
	if opts.frame_options != '' {
		headers << SecurityHeader{
			name:  .x_frame_options
			value: opts.frame_options
		}
	}
	if opts.referrer_policy != '' {
		headers << SecurityHeader{
			name:  .referrer_policy
			value: opts.referrer_policy
		}
	}
	if opts.content_security_policy != '' {
		headers << SecurityHeader{
			name:  .content_security_policy
			value: opts.content_security_policy
		}
	}
	if opts.permissions_policy != '' {
		headers << SecurityHeader{
			name:  .permissions_policy
			value: opts.permissions_policy
		}
	}
	if opts.hsts_max_age > 0 {
		mut value := 'max-age=${opts.hsts_max_age}'
		if opts.hsts_include_subdomains {
			value += '; includeSubDomains'
		}
		if opts.hsts_preload {
			value += '; preload'
		}
		headers << SecurityHeader{
			name:  .strict_transport_security
			value: value
		}
	}
	return vix.middleware(fn [headers] (next vix.Handler) vix.Handler {
		return fn [headers, next] (mut c vix.Ctx) ! {
			for header in headers {
				c.resp.append_header(header.name, header.value)!
			}
			if headers.len > 0 {
				c.resp.commit()
			}
			next(mut c)!
		}
	})
}

// validate rejects a configuration that would produce an invalid header or
// silently ignore an HSTS flag, so a mistake fails at startup.
fn validate(opts SecurityHeadersOpts) {
	if opts.hsts_max_age < 0 {
		panic('vix.middleware.security_headers: SecurityHeadersOpts.hsts_max_age must not be negative, got ${opts.hsts_max_age}')
	}
	if opts.hsts_max_age == 0 && (opts.hsts_include_subdomains || opts.hsts_preload) {
		panic('vix.middleware.security_headers: hsts_include_subdomains and hsts_preload require a positive hsts_max_age')
	}
	check_value('frame_options', opts.frame_options)
	check_value('referrer_policy', opts.referrer_policy)
	check_value('content_security_policy', opts.content_security_policy)
	check_value('permissions_policy', opts.permissions_policy)
}

// check_value rejects a header value with a control byte: a response header is
// one line, and a value the writer would refuse is a configuration error.
fn check_value(field string, value string) {
	for ch in value {
		if ch < 0x20 || ch == 0x7f {
			panic('vix.middleware.security_headers: SecurityHeadersOpts.${field} contains a control character')
		}
	}
}
