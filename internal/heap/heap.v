module heap

// HeapScope switches the current thread to ordinary heap allocation under
// -prealloc. Long-lived state — a detached connection, a hub client, a worker —
// outlives the request arena and the loop thread arena, so it must not be
// allocated there.
pub struct HeapScope {
mut:
	token voidptr
}

// begin opens a heap scope. It compiles to nothing without `-prealloc`.
pub fn begin() HeapScope {
	$if prealloc {
		return HeapScope{
			token: unsafe { prealloc_heap_begin() }
		}
	}
	return HeapScope{}
}

// end restores the previous allocator and marks the scope closed, so a second
// call is a no-op.
@[inline]
pub fn (mut s HeapScope) end() {
	$if prealloc {
		if !isnil(s.token) {
			unsafe { prealloc_heap_end(s.token) }
			s.token = unsafe { nil }
		}
	}
}

// grow grows a heap-owned slice to at least `needed` elements and releases the
// old backing buffer. The slice stays visible to the GC under `-prealloc` and a
// no-GC build does not leak the old capacity.
pub fn grow[T](mut buf []T, needed int) {
	if buf.cap >= needed {
		return
	}
	$if prealloc {
		old := buf
		mut scope := begin()
		buf.ensure_cap(needed)
		if !isnil(old.data) && old.cap > 0 {
			unsafe { old.free() }
		}
		scope.end()
	} $else {
		buf.ensure_cap(needed)
	}
}

// release frees a heap-owned array under the same policy as `grow`.
pub fn release[T](a []T) {
	if isnil(a.data) || a.cap == 0 {
		return
	}
	mut owned := a
	$if prealloc {
		mut scope := begin()
		unsafe { owned.free() }
		scope.end()
	} $else {
		unsafe { owned.free() }
	}
}

// release_ptr frees a single heap-owned block. GC builds leave it to the
// collector; a no-GC build returns it to the allocator.
pub fn release_ptr(ptr voidptr) {
	if isnil(ptr) {
		return
	}
	$if prealloc {
		mut scope := begin()
		unsafe { free(ptr) }
		scope.end()
	} $else {
		$if !gcboehm && !vgc {
			unsafe { free(ptr) }
		}
	}
}

// release_string frees a string allocated on the heap. A literal or an empty
// string is left alone by `string.free`.
pub fn release_string(s string) {
	if s.len == 0 {
		return
	}
	mut scope := begin()
	unsafe { s.free() }
	scope.end()
}
