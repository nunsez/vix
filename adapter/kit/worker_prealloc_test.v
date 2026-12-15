// vtest vflags: -prealloc
module kit

import vix

// The `-prealloc` half of the worker contract: a path that lives in the request
// arena is copied into the worker's reusable buffer, so the transport can read it
// after the arena is freed, while the slices and the header block stay in the
// arena and the worker keeps none of them. This file is compiled only with
// `-prealloc`; the default build has no arena to copy out of.

// test_stable_path_copies_only_an_arena_path checks the file-path half of the
// arena rule: a path built from request data is copied into the worker's reusable
// buffer, while a literal is returned as is.
fn test_stable_path_copies_only_an_arena_path() {
	arena := arena_begin()
	n := 3
	arena_path := '/tmp/file' + n.str()
	assert unsafe { prealloc_scope_owns(arena, voidptr(arena_path.str)) }, 'expected the path in the arena'
	arena_leave(arena)
	mut w := new_worker()
	copied := w.stable_path(arena, arena_path)
	assert copied == arena_path, 'expected the same path, got "${copied}"'
	assert unsafe { !prealloc_scope_owns(arena, voidptr(copied.str)) }, 'expected a copy off the arena'
	assert unsafe { tos(w.path_buf.data, w.path_buf.len) } == arena_path, 'expected the copy in the worker buffer'
	literal := '/static/app.css'
	kept := w.stable_path(arena, literal)
	assert kept == literal, 'expected a literal unchanged, got "${kept}"'
	arena_free_after(arena)
}

// test_the_worker_keeps_no_arena_header_block is the regression this build needs:
// a header block grown inside the request scope must not be stored on the worker,
// because the next request would append into memory the arena has freed.
fn test_the_worker_keeps_no_arena_header_block() {
	arena := arena_begin()
	mut w := new_worker()
	mut c := vix.Ctx{}
	w.seed(mut c)
	c.resp.append_header(.etag, 'W/"1"')!
	assert unsafe { prealloc_scope_owns(arena, voidptr(c.resp.headers.data)) }, 'expected the block in the arena'
	w.store(&c)
	assert w.headers.len == 0, 'expected the worker to keep no arena block'
	mut next := vix.Ctx{}
	w.seed(mut next)
	assert next.resp.headers.len == 0, 'expected the next request to start with an empty block'
	arena_leave(arena)
	arena_free_after(arena)
}

// test_the_worker_keeps_no_arena_body_buffer is the `Bytes` half of the header
// rule: the body buffer grown in the request arena must not be stored on the
// worker or left on the context after detach.
fn test_the_worker_keeps_no_arena_body_buffer() {
	arena := arena_begin()
	mut w := new_worker()
	mut c := vix.Ctx{}
	w.seed(mut c)
	c.resp.bytes(fn (mut out []u8) ! {
		out << 'hello'.bytes()
	})!
	assert unsafe { prealloc_scope_owns(arena, voidptr(c.resp.body_buf.data)) }, 'expected the body buffer in the arena'
	w.store(&c)
	assert w.body_buf.len == 0, 'expected the worker to keep no arena body buffer'
	w.detach(mut c)
	assert c.resp.body_buf.len == 0, 'expected detach to drop the arena body buffer'
	arena_leave(arena)
	arena_free_after(arena)
}
