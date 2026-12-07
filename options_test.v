module vix

import os
import time

const env_vars = ['VIX_ADDR', 'VIX_ENV', 'VIX_WORKERS', 'VIX_REUSE_CTX', 'VIX_SHUTDOWN_TIMEOUT']

// clear_env removes every variable the options read, so a case starts from a
// known environment whatever the machine has.
fn clear_env() {
	for name in env_vars {
		os.unsetenv(name)
	}
}

fn test_from_env_fills_every_field() {
	clear_env()
	os.setenv('VIX_ADDR', ':9000', true)
	os.setenv('VIX_ENV', 'prod', true)
	os.setenv('VIX_WORKERS', '4', true)
	os.setenv('VIX_REUSE_CTX', 'true', true)
	os.setenv('VIX_SHUTDOWN_TIMEOUT', '1m30s', true)
	got := Options{}.from_env()!
	assert got.addr == ':9000', got.addr
	assert (got.env or { Env.dev }) == .prod, 'expected prod, got ${got.env}'
	assert got.workers == 4, 'expected 4 workers, got ${got.workers}'
	assert got.reuse_ctx or { false }, 'expected reuse_ctx to be on'
	assert got.shutdown_timeout == 90 * time.second, got.shutdown_timeout.str()
	clear_env()
}

fn test_an_unset_environment_leaves_the_zero_value() {
	clear_env()
	got := Options{}.from_env()!
	assert got.addr == '', got.addr
	assert got.env == none, 'an unset env must stay none, got ${got.env}'
	assert got.workers == 0
	assert got.reuse_ctx == none, 'an unset flag must stay none, got ${got.reuse_ctx}'
	assert got.shutdown_timeout == 0
}

fn test_code_values_win_over_the_environment() {
	clear_env()
	os.setenv('VIX_ADDR', ':9000', true)
	os.setenv('VIX_ENV', 'dev', true)
	os.setenv('VIX_WORKERS', '8', true)
	os.setenv('VIX_REUSE_CTX', 'false', true)
	os.setenv('VIX_SHUTDOWN_TIMEOUT', '1s', true)
	code := Options{
		addr:             '127.0.0.1:8080'
		env:              .prod
		workers:          2
		reuse_ctx:        true
		shutdown_timeout: 5 * time.second
	}
	got := code.from_env()!
	assert got.addr == '127.0.0.1:8080', got.addr
	assert (got.env or { Env.dev }) == .prod, 'expected prod, got ${got.env}'
	assert got.workers == 2, 'expected 2 workers, got ${got.workers}'
	assert got.reuse_ctx or { false }, 'expected reuse_ctx to stay on'
	assert got.shutdown_timeout == 5 * time.second, got.shutdown_timeout.str()
	clear_env()
}

fn test_a_broken_value_for_a_field_set_in_code_is_ignored() {
	clear_env()
	os.setenv('VIX_ENV', 'staging', true)
	os.setenv('VIX_WORKERS', 'many', true)
	os.setenv('VIX_REUSE_CTX', 'yes', true)
	os.setenv('VIX_SHUTDOWN_TIMEOUT', 'soon', true)
	got := Options{
		env:              .prod
		workers:          2
		reuse_ctx:        true
		shutdown_timeout: 5 * time.second
	}.from_env()!
	assert got.workers == 2, got.workers.str()
	assert (got.env or { Env.dev }) == .prod, '${got.env}'
	assert got.reuse_ctx or { false }, 'the flag set in code must survive a broken VIX_REUSE_CTX'
	clear_env()
}

fn test_the_default_of_an_optional_field_is_still_the_code_word() {
	clear_env()
	os.setenv('VIX_ENV', 'prod', true)
	os.setenv('VIX_REUSE_CTX', 'true', true)
	// `.dev` and `false` are settings, not "unset": they must survive the
	// environment, which a plain zero value could not do.
	got := Options{
		env:       .dev
		reuse_ctx: false
	}.from_env()!
	assert (got.env or { Env.prod }) == .dev, 'expected dev, got ${got.env}'
	assert !(got.reuse_ctx or { true }), 'expected reuse_ctx off, got ${got.reuse_ctx}'
	clear_env()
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
		clear_env()
		os.setenv(c.var, c.value, true)
		if got := Options{}.from_env() {
			assert false, '${c.var}=${c.value}: expected an error, got ${got}'
			continue
		} else {
			assert err.msg().contains(c.expect), '${c.var}=${c.value}: expected "${c.expect}", got "${err.msg()}"'
		}
	}
	clear_env()
}

fn test_the_reuse_flag_accepts_the_shell_spellings() {
	for spelling in ['true', 'TRUE', '1'] {
		clear_env()
		os.setenv('VIX_REUSE_CTX', spelling, true)
		got := Options{}.from_env()!
		assert got.reuse_ctx or { false }, '${spelling}: expected reuse_ctx on'
	}
	clear_env()
}
