module heap

// grow grows a heap-owned slice to at least `needed` elements. A no-GC build
// releases the old capacity through the caller's explicit release path.
pub fn grow[T](mut buf []T, needed int) {
	if buf.cap >= needed {
		return
	}
	buf.ensure_cap(needed)
}

// release frees a heap-owned array. GC builds leave it to the collector; a no-GC
// build returns it to the allocator.
pub fn release[T](a []T) {
	if isnil(a.data) || a.cap == 0 {
		return
	}
	$if !gcboehm && !vgc {
		mut owned := a
		unsafe { owned.free() }
	}
}

// release_ptr frees a single heap-owned block. GC builds leave it to the
// collector; a no-GC build returns it to the allocator.
pub fn release_ptr(ptr voidptr) {
	if isnil(ptr) {
		return
	}
	$if !gcboehm && !vgc {
		unsafe { free(ptr) }
	}
}

// release_string frees a string allocated on the heap. A literal or an empty
// string is left alone; GC builds leave it to the collector and a no-GC build
// returns it to the allocator.
pub fn release_string(s string) {
	if s == '' {
		return
	}
	$if !gcboehm && !vgc {
		mut owned := s
		unsafe { owned.free() }
	}
}
