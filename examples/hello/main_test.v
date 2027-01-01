module main

import vix.test

fn test_hello_serves_the_greeting() {
	mut c := test.new(build()!)
	r := c.get('/')
	assert r.status() == 200, r.text()
	assert r.text() == 'hello from vix', r.text()
	assert r.header(.content_type).starts_with('text/plain'), r.header(.content_type)
}
