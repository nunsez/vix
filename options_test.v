module vix

import time

// env_from returns a lookup over a fixed map: a case describes its environment
// as data and nothing touches the process environment, so the cases cannot leak
// into each other or into another test file.
fn vars_lookup(vars map[string]string) fn (key string) string {
	return fn [vars] (key string) string {
		return vars[key] or { '' }
	}
}

fn test_from_env_fills_every_field() {
	got := Options{}.from_lookup(vars_lookup({
		'VIX_ADDR':             ':9000'
		'VIX_ENV':              'prod'
		'VIX_WORKERS':          '4'
		'VIX_REUSE_CTX':        'true'
		'VIX_SHUTDOWN_TIMEOUT': '1m30s'
	}))!
	assert got.addr == ':9000', got.addr
	assert (got.env or { Env.dev }) == .prod, 'expected prod, got ${got.env}'
	assert got.workers == 4, 'expected 4 workers, got ${got.workers}'
	assert got.reuse_ctx or { false }, 'expected reuse_ctx to be on'
	assert got.shutdown_timeout == 90 * time.second, got.shutdown_timeout.str()
}

fn test_an_unset_environment_leaves_the_zero_value() {
	got := Options{}.from_lookup(vars_lookup({}))!
	assert got.addr == '', got.addr
	assert got.env == none, 'an unset env must stay none, got ${got.env}'
	assert got.workers == 0
	assert got.reuse_ctx == none, 'an unset flag must stay none, got ${got.reuse_ctx}'
	assert got.shutdown_timeout == 0
}

fn test_code_values_win_over_the_environment() {
	code := Options{
		addr:             '127.0.0.1:8080'
		env:              .prod
		workers:          2
		reuse_ctx:        true
		shutdown_timeout: 5 * time.second
	}
	got := code.from_lookup(vars_lookup({
		'VIX_ADDR':             ':9000'
		'VIX_ENV':              'dev'
		'VIX_WORKERS':          '8'
		'VIX_REUSE_CTX':        'false'
		'VIX_SHUTDOWN_TIMEOUT': '1s'
	}))!
	assert got.addr == '127.0.0.1:8080', got.addr
	assert (got.env or { Env.dev }) == .prod, 'expected prod, got ${got.env}'
	assert got.workers == 2, 'expected 2 workers, got ${got.workers}'
	assert got.reuse_ctx or { false }, 'expected reuse_ctx to stay on'
	assert got.shutdown_timeout == 5 * time.second, got.shutdown_timeout.str()
}

fn test_a_broken_value_for_a_field_set_in_code_is_ignored() {
	got := Options{
		env:              .prod
		workers:          2
		reuse_ctx:        true
		shutdown_timeout: 5 * time.second
	}.from_lookup(vars_lookup({
		'VIX_ENV':              'staging'
		'VIX_WORKERS':          'many'
		'VIX_REUSE_CTX':        'yes'
		'VIX_SHUTDOWN_TIMEOUT': 'soon'
	}))!
	assert got.workers == 2, got.workers.str()
	assert (got.env or { Env.dev }) == .prod, '${got.env}'
	assert got.reuse_ctx or { false }, 'the flag set in code must survive a broken VIX_REUSE_CTX'
}

fn test_the_default_of_an_optional_field_is_still_the_code_word() {
	// `.dev` and `false` are settings, not "unset": they must survive the
	// environment, which a plain zero value could not do.
	got := Options{
		env:       .dev
		reuse_ctx: false
	}.from_lookup(vars_lookup({
		'VIX_ENV':       'prod'
		'VIX_REUSE_CTX': 'true'
	}))!
	assert (got.env or { Env.prod }) == .dev, 'expected dev, got ${got.env}'
	assert !(got.reuse_ctx or { true }), 'expected reuse_ctx off, got ${got.reuse_ctx}'
}

// BadEnvCase is one malformed variable and the phrase its error must name.
struct BadEnvCase {
	var    string
	value  string
	expect string
}

const bad_env_cases = [
	BadEnvCase{'VIX_ENV', 'staging', 'VIX_ENV must be "dev" or "prod"'},
	BadEnvCase{'VIX_WORKERS', 'many', 'VIX_WORKERS must be a positive integer'},
	BadEnvCase{'VIX_WORKERS', '0', 'VIX_WORKERS must be a positive integer'},
	BadEnvCase{'VIX_WORKERS', '-2', 'VIX_WORKERS must be a positive integer'},
	BadEnvCase{'VIX_REUSE_CTX', 'yes', 'VIX_REUSE_CTX must be "true" or "false"'},
	BadEnvCase{'VIX_SHUTDOWN_TIMEOUT', 'soon', 'VIX_SHUTDOWN_TIMEOUT must be a duration'},
	BadEnvCase{'VIX_SHUTDOWN_TIMEOUT', '-1s', 'VIX_SHUTDOWN_TIMEOUT must not be negative'},
]

@[assert_continues]
fn test_a_malformed_variable_is_an_error() {
	for c in bad_env_cases {
		if got := Options{}.from_lookup(vars_lookup({
			c.var: c.value
		})) {
			assert false, '${c.var}=${c.value}: expected an error, got ${got}'
			continue
		} else {
			assert err.msg().contains(c.expect), '${c.var}=${c.value}: expected "${c.expect}", got "${err.msg()}"'
		}
	}
}

fn test_the_reuse_flag_accepts_the_shell_spellings() {
	for spelling in ['true', 'TRUE', '1'] {
		got := Options{}.from_lookup(vars_lookup({
			'VIX_REUSE_CTX': spelling
		}))!
		assert got.reuse_ctx or { false }, '${spelling}: expected reuse_ctx on'
	}
}
