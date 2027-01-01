module main

import vix
import vix.test

fn test_static_mount_serves_the_public_tree() {
	mut c := test.new(build(@DIR + '/public')!)
	css := c.get('/assets/app.css')
	assert css.status() == 200, css.text()
	assert css.header(.content_type).starts_with('text/css'), css.header(.content_type)
	assert css.raw().body is vix.File, 'expected a File body'
	assert css.header(.cache_control).contains('max-age=3600'), css.header(.cache_control)

	head := c.head('/assets/app.css')
	assert head.status() == 200, head.text()

	index := c.get('/')
	assert index.status() == 200, index.text()
	assert index.raw().body is vix.File, 'expected a File body'
	assert c.get('/assets/missing.css').status() == 404
}
