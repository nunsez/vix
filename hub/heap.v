module hub

import vix.internal.heap as vheap

fn heap_scope() vheap.HeapScope {
	return vheap.begin()
}

fn grow_heap[T](mut buf []T, needed int) {
	vheap.grow(mut buf, needed)
}

fn free_heap[T](a []T) {
	vheap.release(a)
}

// free_heap_client releases a Client allocated on the ordinary heap.
fn free_heap_client(c &Client) {
	vheap.release_ptr(c)
}

// free_heap_ptr releases one heap-allocated block.
fn free_heap_ptr(ptr voidptr) {
	vheap.release_ptr(ptr)
}

// free_heap_string releases a heap-owned string.
fn free_heap_string(s string) {
	vheap.release_string(s)
}
