module main

import vix.test

fn test_every_level_runs_in_registration_order() {
	mut c := test.new(build()!)
	r := c.get('/api/count')
	assert r.status() == 200, r.text()
	assert r.text() == '1', r.text()
	trace := r.header_values_custom('X-Trace')
	assert trace == ['global', 'pipeline', 'group', 'route'], '${trace}'
	second := c.get('/api/count')
	assert second.text() == '2', second.text()
	second_trace := second.header_values_custom('X-Trace')
	assert second_trace == ['global', 'pipeline', 'group', 'route'], '${second_trace}'
}

fn test_the_global_chain_sees_a_miss() {
	mut c := test.new(build()!)
	r := c.get('/missing')
	assert r.status() == 404, r.text()
	trace := r.header_values_custom('X-Trace')
	assert trace == ['global'], '${trace}'
}
