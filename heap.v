module vix

import vix.internal.heap as vheap

// heap_scope switches this thread to ordinary heap allocation until the returned
// scope is ended. The pair compiles to nothing without `-prealloc`.
fn heap_scope() vheap.HeapScope {
	return vheap.begin()
}
