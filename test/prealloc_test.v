// vtest vflags: -prealloc -d prealloc_stats
module test

import vix

// PreallocState is the application state of this file.
@[heap]
struct PreallocState {}

// test_requests_do_not_grow_the_arena sends requests through the in-process
// client under `-prealloc`. The client runs each request in a heap scope, so the
// response and the cookie jar outlive the call and no request allocation stays in
// the thread arena.
fn test_requests_do_not_grow_the_arena() {
	app := vix.new(&PreallocState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/x', fn (mut c vix.Ctx) ! {
			c.resp.text('hello ' + c.req.param('n'))
		})!
	})!
	mut c := new(app)
	for _ in 0 .. 100 {
		c.get('/x')
	}
	before := prealloc_stats_snapshot()
	assert before.enabled, 'the test needs -d prealloc_stats'
	for _ in 0 .. 2_000 {
		c.get('/x')
	}
	after := prealloc_stats_snapshot()
	grown := i64(after.used_bytes) - i64(before.used_bytes)
	assert grown < 64 * 1024, 'requests grew the arena by ${grown} bytes'
}
