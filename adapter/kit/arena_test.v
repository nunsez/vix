// vtest vflags: -prealloc
module kit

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
