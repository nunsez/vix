module main

import os
import vix
import vix.test

fn test_a_missing_secret_fails_with_the_variable_name() {
	os.unsetenv('SESSION_SECRET')
	build() or {
		assert err.msg().contains('SESSION_SECRET'), err.msg()
		assert err.msg().contains('is not set'), err.msg()
		return
	}
	assert false, 'build must fail without SESSION_SECRET'
}

fn test_the_environment_sets_the_options_and_the_secret_unlocks_the_build() {
	os.setenv('SESSION_SECRET', 'a-test-secret', true)
	defer {
		os.unsetenv('SESSION_SECRET')
	}
	os.setenv('VIX_ENV', 'prod', true)
	defer {
		os.unsetenv('VIX_ENV')
	}
	opts := config()!
	assert opts.env or { vix.Env.dev } == .prod
	assert opts.addr == ':8080', opts.addr
	mut client := test.new(build()!)
	health := client.get('/health')
	assert health.status() == 200, health.text()
	assert health.text().contains('"env":"prod"'), health.text()
}

fn test_a_development_boot_has_an_address_and_a_base_url() {
	os.setenv('SESSION_SECRET', 'a-test-secret', true)
	defer {
		os.unsetenv('SESSION_SECRET')
	}
	opts := config()!
	assert opts.addr == '127.0.0.1:8080', opts.addr
	assert opts.base_url == 'http://127.0.0.1:8080', opts.base_url
}
