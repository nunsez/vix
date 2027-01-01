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
		'VIX_BASE_URL':         'https://api.example.com'
		'VIX_ENV':              'prod'
		'VIX_WORKERS':          '4'
		'VIX_SHUTDOWN_TIMEOUT': '1m30s'
	}))!
	assert got.base_url == 'https://api.example.com', got.base_url
	assert (got.env or { Env.dev }) == .prod, 'expected prod, got ${got.env}'
	assert got.workers == 4, 'expected 4 workers, got ${got.workers}'
	assert got.shutdown_timeout == 90 * time.second, got.shutdown_timeout.str()
}

fn test_an_unset_environment_leaves_the_zero_value() {
	got := Options{}.from_lookup(vars_lookup({}))!
	assert got.base_url == '', got.base_url
	assert got.env == none, 'an unset env must stay none, got ${got.env}'
	assert got.workers == 0
	assert got.shutdown_timeout == 0
}

fn test_code_values_win_over_the_environment() {
	code := Options{
		base_url:         'https://code.example.com'
		env:              .prod
		workers:          2
		shutdown_timeout: 5 * time.second
	}
	got := code.from_lookup(vars_lookup({
		'VIX_BASE_URL':         'https://env.example.com'
		'VIX_ENV':              'dev'
		'VIX_WORKERS':          '8'
		'VIX_SHUTDOWN_TIMEOUT': '1s'
	}))!
	assert got.base_url == 'https://code.example.com', got.base_url
	assert (got.env or { Env.dev }) == .prod, 'expected prod, got ${got.env}'
	assert got.workers == 2, 'expected 2 workers, got ${got.workers}'
	assert got.shutdown_timeout == 5 * time.second, got.shutdown_timeout.str()
}

fn test_a_broken_value_for_a_field_set_in_code_is_ignored() {
	got := Options{
		env:              .prod
		workers:          2
		shutdown_timeout: 5 * time.second
	}.from_lookup(vars_lookup({
		'VIX_ENV':              'staging'
		'VIX_WORKERS':          'many'
		'VIX_SHUTDOWN_TIMEOUT': 'soon'
	}))!
	assert got.workers == 2, got.workers.str()
	assert (got.env or { Env.dev }) == .prod, '${got.env}'
}

fn test_a_worker_count_outside_the_range_is_an_error() {
	for bad in [-1, -100, 4097] {
		if got := Options{
			workers: bad
		}.from_lookup(vars_lookup({})) {
			assert false, 'workers=${bad}: expected an error, got ${got}'
			continue
		} else {
			assert err.msg().contains('Options.workers'), 'workers=${bad}: got "${err.msg()}"'
		}
	}
}

fn test_the_default_of_an_optional_field_is_still_the_code_word() {
	// `.dev` is a setting, not "unset": it must survive the environment, which a
	// plain zero value could not do.
	got := Options{
		env: .dev
	}.from_lookup(vars_lookup({
		'VIX_ENV': 'prod'
	}))!
	assert (got.env or { Env.prod }) == .dev, 'expected dev, got ${got.env}'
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
	BadEnvCase{'VIX_WORKERS', '4097', 'VIX_WORKERS must not exceed 4096'},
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

fn test_a_negative_shutdown_timeout_in_code_is_an_error() {
	if got := Options{
		shutdown_timeout: -time.second
	}.from_lookup(vars_lookup({})) {
		assert false, 'expected an error for a negative shutdown_timeout, got ${got}'
	} else {
		assert err.msg().contains('shutdown_timeout'), 'got "${err.msg()}"'
	}
}

fn test_body_buffer_max_defaults_and_is_validated() {
	assert Options{}.body_buffer_limit() == default_body_buffer_max
	got := Options{
		body_buffer_max: 262144
	}.from_lookup(vars_lookup({}))!
	assert got.body_buffer_limit() == 262144
	if got_bad := Options{
		body_buffer_max: -1
	}.from_lookup(vars_lookup({})) {
		assert false, 'expected an error for a negative body_buffer_max, got ${got_bad}'
	} else {
		assert err.msg().contains('body_buffer_max'), 'got "${err.msg()}"'
	}
}
