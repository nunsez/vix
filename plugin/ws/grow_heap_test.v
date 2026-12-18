// vtest vflags: -prealloc
module ws

import vix.internal.heap as vheap

// test_grow_heap_allocates_outside_the_current_arena grows a connection buffer
// while a request arena is current, ends the arena, and checks the buffer still
// holds its bytes. A growth that landed in the arena would be invalidated when
// the scope ended.
fn test_grow_heap_allocates_outside_the_current_arena() {
	token := unsafe { prealloc_heap_begin() }
	mut buf := []u8{cap: 2}
	unsafe { prealloc_heap_end(token) }
	buf << u8(7)
	scope := unsafe { prealloc_scope_begin() }
	vheap.grow(mut buf, 4096)
	for i in 1 .. 4096 {
		buf << u8(i & 0xff)
	}
	unsafe { prealloc_scope_end(scope) }
	assert buf.len == 4096
	assert buf[0] == 7
	for i in 1 .. 4096 {
		assert buf[i] == u8(i & 0xff)
	}
}
