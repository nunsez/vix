module kit

import vix

// Worker is the scratch an adapter keeps between requests: the response header
// block and body buffer, the three request slices a fresh `Ctx` is seeded with,
// and the buffer that holds a file path across the request arena. One instance
// belongs to one thread and is never shared, so an adapter that builds a fresh
// context per request still allocates none of these slices.
//
// How long an instance lives is the adapter's choice. One per thread is the
// default shape: the context is dead once the request is answered, so the next
// request on the thread takes the slices back. An adapter whose context can
// outlive its request — `Ctx.detach` hands the connection, and the context with
// it, to another owner — keeps one per connection instead, because `store` runs
// before the takeover and would otherwise hand the same slices to two contexts
// at once. `viper` is the second shape.
//
// A `-prealloc` build keeps nothing but the file-path buffer: the slices and the
// header block live in the request arena, so `seed` and `store` compile to
// nothing and the chain allocates them there.
@[params]
pub struct WorkerOpts {
pub:
	// body_buffer_max drops a GC-retained body buffer whose capacity is above the
	// limit after the response is serialized. Zero means no limit.
	body_buffer_max int
}

@[heap]
pub struct Worker {
mut:
	body_buffer_max int
	// headers is the response header block. It lives outside the arena because
	// its capacity must survive the request; under `-prealloc` it is
	// request-scoped instead and this field stays empty.
	headers []u8
	// body_buf is the reusable byte buffer of a `Bytes` body, kept for the same
	// reason and in the same way as the header block.
	body_buf []u8
	// path_buf holds the copy of an arena-owned file path, which the transport
	// reads after the handler returned and the arena is freed.
	path_buf []u8
	// header_kvs, param_kvs and state_kvs are the request slices handed to the
	// fresh `Ctx` of every request, so the dispatcher and the header accessor
	// append into an array that already has the capacity. Under `-prealloc` they
	// are never seeded: an array grown inside the request scope dies with it.
	header_kvs []vix.HeaderKV
	param_kvs  []vix.ParamKV
	state_kvs  []vix.StateKV
}

// new_worker returns one scratch. An adapter calls it from its transport's
// per-thread setup hook and passes the pointer to every request that thread
// serves, or once per connection when its context outlives a request.
pub fn new_worker(opts WorkerOpts) &Worker {
	return &Worker{
		body_buffer_max: opts.body_buffer_max
	}
}

// configure sets the body-buffer policy of a worker an adapter creates before
// the application options are known, such as `fasthttp`'s per-thread scratch.
pub fn (mut w Worker) configure(opts WorkerOpts) {
	w.body_buffer_max = opts.body_buffer_max
}

// seed hands the worker's slices to a fresh context before dispatch, so a request
// that reads headers, carries path values and stores state grows no array of its
// own. `store` must follow the request on every path, or the worker loses the
// capacity it grew.
//
// Under `-prealloc` nothing is seeded: an array grown inside the request scope
// dies with that scope, so the chain allocates these in the arena and the worker
// keeps none of them.
pub fn (mut w Worker) seed(mut c vix.Ctx) {
	$if !prealloc {
		c.resp.headers = w.headers
		c.resp.body_buf = w.body_buf
		c.req.headers = w.header_kvs
		c.req.params = w.param_kvs
		c.req.state = w.state_kvs
	}
}

// store takes the slices back from the context that grew them, so the next
// request on this worker starts with the same arrays.
pub fn (mut w Worker) store(c &vix.Ctx) {
	$if !prealloc {
		w.headers = c.resp.headers
		if w.body_buffer_max > 0 && c.resp.body_buf.cap > w.body_buffer_max {
			// The response is still serialized from the context's slice; the
			// worker just does not keep the oversized capacity for the next request.
			w.body_buf = []
		} else {
			w.body_buf = c.resp.body_buf
		}
		w.header_kvs = c.req.headers
		w.param_kvs = c.req.params
		w.state_kvs = c.req.state
	}
}

// detach drops the request slices a reused context still points at. Under
// `-prealloc` they were grown inside the request scope, which is freed by the time
// the response has been written, so a context that keeps them would append into
// memory the arena already reclaimed. The default build keeps them: `seed` and
// `store` hand the worker's own arrays back and forth.
pub fn (mut w Worker) detach(mut c vix.Ctx) {
	$if prealloc {
		c.resp.headers = []
		c.resp.body_buf = []
		c.req.headers = []
		c.req.params = []
		c.req.state = []
	}
}

// stable_path returns `s` when it does not live in the request arena, and a copy
// in the worker's reusable buffer when it does. Only the file path needs it: it
// is the one response part the adapter reads after the handler returns, and the
// arena is freed before the transport opens the file. The buffer belongs to the
// worker, so the copy costs one growth per worker and no allocation per request.
pub fn (mut w Worker) stable_path(arena voidptr, s string) string {
	$if prealloc {
		if s != '' && !isnil(arena)
			&& unsafe { prealloc_scope_owns(arena, voidptr(s.str)) } {
			w.path_buf.clear()
			unsafe { w.path_buf.push_many(s.str, s.len) }
			return unsafe { tos(w.path_buf.data, w.path_buf.len) }
		}
	}
	return s
}
