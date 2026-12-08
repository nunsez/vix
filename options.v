module vix

import os
import strconv
import time

// default_shutdown_timeout is how long a graceful shutdown waits for the
// in-flight requests when neither the code nor the environment set a timeout.
const default_shutdown_timeout = 10 * time.second

// Options is the deployment configuration of an application. A field left at its
// zero value is taken from the environment by `from_env`, and a value written in
// code wins over the environment.
//
// `env` and `reuse_ctx` are optional because their zero values are settings of
// their own: `none` means "take it from the environment", while `.dev`, `.prod`,
// `true` and `false` are decisions the code made and the environment cannot
// override. The other four have a zero that is not a setting — an empty address,
// no worker count, no timeout, a zero limit — so their zero means "unset".
//
// The type is `@[params]`, so a caller sets only the fields it means:
//
//	app.configure(workers: 4)
//	Options{addr: ':8080'}.from_env()!
//
// `workers` is resolved and passed to the adapter, but the `fasthttp` adapter
// ignores it: its pool size is fixed by the transport. It is still resolved so an
// adapter with a configurable pool, and the test client, see the same value.
@[params]
pub struct Options {
pub mut:
	addr             string
	env              ?Env
	workers          int
	reuse_ctx        ?bool
	shutdown_timeout time.Duration
	limits           Limits
}

// from_env returns a copy of `o` with every field the code left unset — `none` for
// the optional two, the zero value for the rest — taken from `VIX_ADDR`,
// `VIX_ENV`, `VIX_WORKERS`, `VIX_REUSE_CTX` and `VIX_SHUTDOWN_TIMEOUT`. A
// variable that does not parse is an error, but only for a field the code left
// unset: an environment variable never overrides a value written in code, so a
// deployment typo cannot break a hard-coded setting.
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
	if out.addr == '' {
		out.addr = lookup('VIX_ADDR')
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
	if out.reuse_ctx == none {
		value := lookup('VIX_REUSE_CTX')
		if value != '' {
			out.reuse_ctx = reuse_ctx_from(value)!
		}
	}
	if out.shutdown_timeout == 0 {
		value := lookup('VIX_SHUTDOWN_TIMEOUT')
		if value != '' {
			out.shutdown_timeout = shutdown_timeout_from(value)!
		}
	}
	return out
}

// shutdown_limit is the resolved shutdown timeout: the configured value, or the
// default when the code and the environment left it unset. The zero means "unset"
// like every other `Options` field, so the default lives here and not in the
// struct.
fn (o Options) shutdown_limit() time.Duration {
	return if o.shutdown_timeout > 0 { o.shutdown_timeout } else { default_shutdown_timeout }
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
	return n
}

// reuse_ctx_from parses the reuse flag. `1`/`0` are accepted because that is what
// a shell script or a container manifest writes most often.
fn reuse_ctx_from(value string) !bool {
	return match value.to_lower() {
		'true', '1' { true }
		'false', '0' { false }
		else { vix_error('VIX_REUSE_CTX must be "true" or "false", got "${value}"') }
	}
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
