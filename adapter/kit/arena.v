module kit

// The per-request arena lifecycle. An adapter that serves a request under
// `-prealloc` opens a scope before the handler, leaves it before it serializes
// and frees it after the write, so everything the handler allocated is released
// in one step. Every function compiles to nothing without `-prealloc`, so the
// default build has no scope to open or free and a caller needs no branch of its
// own.

// arena_begin opens the per-request bump arena and returns its scope, or a nil
// pointer when the build has no `-prealloc`.
@[inline]
pub fn arena_begin() voidptr {
	$if prealloc {
		return unsafe { prealloc_scope_begin() }
	}
	return unsafe { nil }
}

// arena_leave detaches the scope from the current thread without freeing it, so
// the data stays readable while the response is serialized on the normal heap.
@[inline]
pub fn arena_leave(arena voidptr) {
	$if prealloc {
		if !isnil(arena) {
			unsafe { prealloc_scope_leave(arena) }
		}
	}
}

// arena_free_after frees a scope that was already left. It is safe to call from
// any thread and does nothing without `-prealloc`.
@[inline]
pub fn arena_free_after(arena voidptr) {
	$if prealloc {
		if !isnil(arena) {
			unsafe { prealloc_scope_free_after(arena) }
		}
	}
}

// arena_end frees a scope that may be either current or already left. It is what
// a stream path uses, because the writer decides when it has to leave.
@[inline]
pub fn arena_end(arena voidptr) {
	$if prealloc {
		if !isnil(arena) {
			unsafe { prealloc_scope_end(arena) }
		}
	}
}
