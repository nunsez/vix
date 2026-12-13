// vtest vflags: -prealloc
module kit

import vix

// The `-prealloc` half of the arena contract: a scope collects what the handler
// allocates, the data survives leaving the scope, and the caller frees it after
// the response is written. This file is compiled only with `-prealloc`; the
// default build has no arena to test. `arena_end`, the variant the stream path
// uses, is covered by the adapter's stream test.

// test_the_arena_owns_handler_allocations checks the primitive the request path
// relies on: a scope collects what the handler allocates, the data survives
// `leave`, and `free_after` releases it.
fn test_the_arena_owns_handler_allocations() {
	arena := arena_begin()
	assert !isnil(arena), 'expected an arena under -prealloc'
	n := 8
	s := 'vix' + n.str()
	assert unsafe { prealloc_scope_owns(arena, voidptr(s.str)) }, 'expected the string in the arena'
	arena_leave(arena)
	assert s == 'vix8', 'expected the data to survive leaving the arena'
	arena_free_after(arena)
}

// test_detach_drops_what_the_scope_owned pins the contract of a reused context: a
// transport that serves many requests through one `Ctx` must not carry a slice
// that pointed into the scope it just freed, because the next request would append
// into memory the arena reclaimed.
fn test_detach_drops_what_the_scope_owned() {
	mut w := new_worker()
	mut c := vix.Ctx{}
	c.resp.headers = []u8{cap: 16}
	c.req.headers = []vix.HeaderKV{cap: 4}
	c.req.params = []vix.ParamKV{cap: 2}
	c.req.state = []vix.StateKV{cap: 2}
	w.detach(mut c)
	assert c.resp.headers.data == unsafe { nil } && c.resp.headers.cap == 0, 'expected the header block dropped'
	assert c.req.headers.data == unsafe { nil } && c.req.headers.cap == 0, 'expected the request headers dropped'
	assert c.req.params.data == unsafe { nil } && c.req.params.cap == 0, 'expected the params dropped'
	assert c.req.state.data == unsafe { nil } && c.req.state.cap == 0, 'expected the state dropped'
}
