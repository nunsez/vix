module hub

// heap_scope switches the current thread to ordinary heap allocation under
// -prealloc. Hub state and connection buffers outlive a request and the loop
// thread's arena, so their allocations must not land in either.
struct HeapScope {
mut:
	token voidptr
}

fn heap_scope() HeapScope {
	$if prealloc {
		return HeapScope{
			token: unsafe { prealloc_heap_begin() }
		}
	}
	return HeapScope{}
}

@[inline]
fn (mut s HeapScope) end() {
	$if prealloc {
		if s.token != unsafe { nil } {
			unsafe { prealloc_heap_end(s.token) }
			s.token = unsafe { nil }
		}
	}
}

// grow_heap grows a heap-owned buffer to at least `needed` elements and releases
// the old buffer. The hub creates its long-lived buffers on the ordinary heap so
// this is safe under both GC and no-GC builds.
fn grow_heap[T](mut buf []T, needed int) {
	if buf.cap >= needed {
		return
	}
	$if prealloc {
		old := buf
		mut scope := heap_scope()
		buf.ensure_cap(needed)
		unsafe { old.free() }
		scope.end()
	} $else {
		buf.ensure_cap(needed)
	}
}

// free_heap releases a heap-owned array under the same policy.
fn free_heap[T](a []T) {
	if a.data == unsafe { nil } {
		return
	}
	mut owned := a
	$if prealloc {
		mut scope := heap_scope()
		unsafe { owned.free() }
		scope.end()
	} $else {
		unsafe { owned.free() }
	}
}

// free_heap_client releases a Client allocated on the ordinary heap. GC builds
// leave it to the collector; a no-GC build returns the block to the allocator.
fn free_heap_client(c &Client) {
	$if prealloc {
		mut scope := heap_scope()
		unsafe { free(c) }
		scope.end()
	} $else {
		$if !gcboehm && !vgc {
			unsafe { free(c) }
		}
	}
}
