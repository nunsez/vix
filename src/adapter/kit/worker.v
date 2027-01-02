module kit

import vix
import vix.internal.heap as vheap

// Worker is the scratch an adapter keeps between requests: the response header
// block and body buffer and the three request slices a fresh `Ctx` is seeded with.
// One instance belongs to one execution lane and is never shared, so an adapter
// that builds a fresh context per request still allocates none of these slices.
//
// How long an instance lives is the adapter's choice. An adapter whose execution
// lane serves one request at a time — `http1` per loop, for example —
// keeps one per lane: the context is dead once the request is answered, the
// adapter clears the borrowed slices before the next request, and the lane takes
// the arrays back. An adapter whose context can outlive its request keeps one per
// connection instead, because `store` runs before the takeover and would otherwise
// hand the same slices to two contexts at once.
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
	// headers is the response header block. It lives outside the request so its
	// capacity survives the request.
	headers []u8
	// body_buf is the reusable byte buffer of a `Bytes` body, kept for the same
	// reason and in the same way as the header block.
	body_buf []u8
	// dropped_body_buf holds an oversized body buffer until the response that still
	// borrows it has been serialized; seed and free release it.
	dropped_body_buf []u8
	// file_buf is the reusable read buffer of an adapter that streams a file
	// body itself instead of handing the descriptor to the kernel.
	file_buf []u8
	// header_kvs, param_kvs and state_kvs are the request slices handed to the
	// fresh `Ctx` of every request, so the dispatcher and the header accessor
	// append into an array that already has the capacity.
	header_kvs []vix.HeaderKV
	param_kvs  []vix.ParamKV
	state_kvs  []vix.StateKV
}

// new_worker returns one scratch. An adapter calls it from its transport's
// per-lane setup hook and passes the pointer to every request that lane serves,
// or once per connection when its context outlives a request.
pub fn new_worker(opts WorkerOpts) &Worker {
	return &Worker{
		body_buffer_max: opts.body_buffer_max
	}
}

// configure sets the body-buffer policy of a worker an adapter creates before
// the application options are known.
pub fn (mut w Worker) configure(opts WorkerOpts) {
	w.body_buffer_max = opts.body_buffer_max
}

// seed hands the worker's slices to a fresh context before dispatch, so a request
// that reads headers, carries path values and stores state grows no array of its
// own. `store` must follow the request on every path, or the worker loses the
// capacity it grew.
pub fn (mut w Worker) seed(mut c vix.Ctx) {
	if w.dropped_body_buf.len > 0 || w.dropped_body_buf.cap > 0 {
		vheap.release(w.dropped_body_buf)
		w.dropped_body_buf = []u8{}
	}
	c.resp.headers = w.headers
	c.resp.body_buf = w.body_buf
	c.req.headers = w.header_kvs
	c.req.params = w.param_kvs
	c.req.state = w.state_kvs
}

// free releases the reusable arrays and empties the scratch. It is called after
// the execution lane stops; a no-GC build returns the arrays to the allocator,
// while a GC build lets the collector reclaim them.
pub fn (mut w Worker) free() {
	vheap.release(w.headers)
	vheap.release(w.body_buf)
	vheap.release(w.dropped_body_buf)
	vheap.release(w.file_buf)
	vheap.release(w.header_kvs)
	vheap.release(w.param_kvs)
	vheap.release(w.state_kvs)
	w.headers = []u8{}
	w.body_buf = []u8{}
	w.dropped_body_buf = []u8{}
	w.file_buf = []u8{}
	w.header_kvs = []vix.HeaderKV{}
	w.param_kvs = []vix.ParamKV{}
	w.state_kvs = []vix.StateKV{}
}

// file_buffer returns a reusable slice of at least `size` bytes for streaming a
// file body. The bytes are borrowed from the worker and stay valid until the next
// call or `free`.
pub fn (mut w Worker) file_buffer(size int) []u8 {
	if w.file_buf.len < size {
		vheap.release(w.file_buf)
		w.file_buf = []u8{len: size}
	}
	return w.file_buf
}

// store takes the slices back from the context that grew them, so the next
// request on this worker starts with the same arrays.
pub fn (mut w Worker) store(c &vix.Ctx) {
	w.headers = c.resp.headers
	if w.body_buffer_max > 0 && c.resp.body_buf.cap > w.body_buffer_max {
		// The response is still serialized from the context's slice; the
		// worker keeps it in `dropped_body_buf` until the next seed or free, then
		// returns it to the allocator in a no-GC build.
		w.dropped_body_buf = c.resp.body_buf
		w.body_buf = []u8{}
	} else {
		w.body_buf = c.resp.body_buf
	}
	w.header_kvs = c.req.headers
	w.param_kvs = c.req.params
	w.state_kvs = c.req.state
}
