module vix

// HeapScope is the allocation policy a detached request switched to: from the
// `detach` on, everything the handler builds belongs to the connection and not to
// the request. A `-prealloc` transport serves one request inside a
// `prealloc_scope` and frees it when the handler returns, so a value kept for a
// detached connection would be read after its memory was reused by the next
// request on that thread. While the scope is open, allocations go to the ordinary
// heap instead.
//
// The scope is opened by `Ctx.detach` and closed by `App.serve_into`, both on the
// thread that serves the request and before the transport frees the arena, so a
// handler never names it.
struct HeapScope {
mut:
	token voidptr
}

// heap_scope switches this thread to ordinary heap allocation until the returned
// scope is ended. The pair compiles to nothing without `-prealloc`.
fn heap_scope() HeapScope {
	$if prealloc {
		return HeapScope{
			token: unsafe { prealloc_heap_begin() }
		}
	}
	return HeapScope{}
}

// end restores the allocation policy the scope replaced and marks the scope as
// closed, so a second call is a no-op and a reused context cannot end it twice.
@[inline]
fn (mut s HeapScope) end() {
	$if prealloc {
		if s.token != unsafe { nil } {
			unsafe { prealloc_heap_end(s.token) }
			s.token = unsafe { nil }
		}
	}
}
