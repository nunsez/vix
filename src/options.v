module vix

import os
import strconv
import time

// default_shutdown_timeout is how long a graceful shutdown waits for the
// in-flight requests when neither the code nor the environment set a timeout.
const default_shutdown_timeout = 10 * time.second

// default_body_buffer_max is the capacity above which a GC-retained `Bytes` body
// buffer is dropped after a response. It is above the pages the benchmark
// measures, so ordinary answers keep their buffer while a pathological large one
// does not stay resident on every connection.
const default_body_buffer_max = 256 * 1024

// max_workers is the ceiling on the event loops an application may start. Past a
// few thousand threads the scheduler costs more than the loops, and a typo in a
// worker count must fail the start instead of exhausting the process.
const max_workers = 4096

// Options is the deployment configuration of an application. A field left at its
// zero value is taken from the environment by `from_env`, and a value written in
// code wins over the environment.
//
// `env` is optional because its zero value is a setting of its own: `none` means
// "take it from the environment", while `.dev` and `.prod` are decisions the code
// made and the environment cannot override. The others have a zero that is not a
// setting — no worker count, no timeout, a zero limit, no base URL, an unset
// multipart threshold or directory — so their zero means "unset".
//
// The type is `@[params]`, so a caller sets only the fields it means:
//
//	app.configure(workers: 4)
//	Options{}.from_env()!
//
// `base_url` is the origin `url_for` puts in front of a path; it has no default,
// so `url_for` is an error until it is set, while `path_for` never needs it.
//
// `workers` is resolved and passed to the adapter and the test client, so every
// transport and test sees the same value. A negative value, or one above
// `max_workers`, fails `from_env` and `App.run`.
//
// `trusted_proxy` names the networks a request may arrive through, as CIDRs:
//
//	app.configure(trusted_proxy: ['10.0.0.0/8', '2001:db8::/32'])
//
// A peer that is not in the list is the client, and its forwarding headers are
// ignored — otherwise any caller could name itself. A peer that is in the list
// is a hop of the deployment, and `Request.client_ip` reads the chain it
// forwarded. The list has no environment variable: which proxies are trusted is
// a decision about the deployment, not a per-host setting, and a typo in an
// environment variable would silently trust the wrong network. A malformed entry
// fails `App.run`, and a later `configure` replaces the list instead of adding to
// it. The field is optional: leaving it `none` preserves the current list, while
// an explicit empty slice clears it.
//
// `body_buffer_max` caps a GC-retained `Bytes` body buffer: after the response is
// serialized, a worker drops the buffer when its capacity is above the limit, so
// one large answer does not stay resident on every connection or worker forever.
// Zero resolves to 256 KiB; a negative value fails `App.run`. The field has no
// environment variable. A producer that knows the body size can reserve it with
// `out.ensure_cap` inside the producer, which works per route.
@[params]
pub struct Options {
pub mut:
	base_url string
	env      ?Env
	// head_to_get routes a HEAD request to the GET route of the same path when
	// no explicit HEAD route is registered. It is enabled when unset, so
	// `head_to_get: false` is the explicit opt-out.
	head_to_get      ?bool
	workers          int
	shutdown_timeout time.Duration
	limits           Limits
	multipart        MultipartOpts
	trusted_proxy    ?[]string
	body_buffer_max  int
}

// from_env returns a copy of `o` with every field the code left unset — `none` for
// the optional one, the zero value for the rest — taken from `VIX_BASE_URL`,
// `VIX_ENV`, `VIX_WORKERS` and `VIX_SHUTDOWN_TIMEOUT`. A variable
// that does not parse is an error, but only for a field the code left unset: an
// environment variable never overrides a value written in code, so a deployment
// typo cannot break a hard-coded setting.
//
// `VIX_SHUTDOWN_TIMEOUT` takes a duration such as `30s` or `1m30s`, and
// `VIX_WORKERS` a positive integer.
pub fn (o Options) from_env() !Options {
	return o.from_lookup(os.getenv)
}

// from_lookup is the seam `from_env` is built on: every variable is read
// through `lookup`, so a test supplies a map instead of mutating the process
// environment and the production path stays one call away.
fn (o Options) from_lookup(lookup fn (key string) string) !Options {
	mut out := o
	if out.base_url == '' {
		out.base_url = lookup('VIX_BASE_URL')
	}
	if out.env == none {
		value := lookup('VIX_ENV')
		if value != '' {
			out.env = env_from(value)!
		}
	}
	if out.workers == 0 {
		value := lookup('VIX_WORKERS')
		if value != '' {
			out.workers = workers_from(value)!
		}
	}
	if out.shutdown_timeout == 0 {
		value := lookup('VIX_SHUTDOWN_TIMEOUT')
		if value != '' {
			out.shutdown_timeout = shutdown_timeout_from(value)!
		}
	}
	if out.workers < 0 {
		return vix_error('Options.workers must not be negative, got ${out.workers}')
	}
	if out.workers > max_workers {
		return vix_error('Options.workers must not exceed ${max_workers}, got ${out.workers}')
	}
	if out.shutdown_timeout < 0 {
		return vix_error('Options.shutdown_timeout must not be negative, got ${out.shutdown_timeout}')
	}
	if out.body_buffer_max < 0 {
		return vix_error('Options.body_buffer_max must not be negative, got ${out.body_buffer_max}')
	}
	return out
}

// trim_trailing_slashes removes the trailing `/` of a base URL, so joining a path
// never doubles a slash. `App.configure` and `App.run` normalize once, so a link
// built per request does not repeat the work.
fn trim_trailing_slashes(s string) string {
	mut end := s.len
	for end > 0 && s[end - 1] == `/` {
		end--
	}
	return s[..end]
}

// shutdown_limit is the resolved shutdown timeout: the configured value, or the
// default when the code and the environment left it unset. The zero means "unset"
// like every other `Options` field, so the default lives here and not in the
// struct.
fn (o Options) shutdown_limit() time.Duration {
	return if o.shutdown_timeout > 0 { o.shutdown_timeout } else { default_shutdown_timeout }
}

// body_buffer_limit is the resolved body-buffer retention limit: the configured
// value, or the default when the code left it unset.
fn (o Options) body_buffer_limit() int {
	return if o.body_buffer_max > 0 { o.body_buffer_max } else { default_body_buffer_max }
}

// env_from parses the run mode. Only the two spellings the enum has are
// accepted, in any case.
fn env_from(value string) !Env {
	return match value.to_lower() {
		'dev' { Env.dev }
		'prod' { Env.prod }
		else { vix_error('VIX_ENV must be "dev" or "prod", got "${value}"') }
	}
}

// workers_from parses the worker count. Zero means "let the server decide", so a
// zero here would be a silent no-op and is rejected instead.
fn workers_from(value string) !int {
	n := strconv.parse_int(value, 10, 32) or {
		return vix_error('VIX_WORKERS must be a positive integer, got "${value}"')
	}
	if n <= 0 {
		return vix_error('VIX_WORKERS must be a positive integer, got "${value}"')
	}
	if n > max_workers {
		return vix_error('VIX_WORKERS must not exceed ${max_workers}, got "${value}"')
	}
	return n
}

// shutdown_timeout_from parses a duration and rejects a negative one: a timeout
// that has already expired would stop the server before it finished serving.
fn shutdown_timeout_from(value string) !time.Duration {
	d := time.parse_duration(value) or {
		return vix_error('VIX_SHUTDOWN_TIMEOUT must be a duration such as "30s", got "${value}"')
	}
	if d < 0 {
		return vix_error('VIX_SHUTDOWN_TIMEOUT must not be negative, got "${value}"')
	}
	return d
}
