module vix

import sync

// worker.v holds the per-worker scratch: the pool that leases a slot and the
// accessor a handler reads it through. A slot belongs to one request at a time
// and goes back to the pool when the request ends, so nothing keys on thread
// identity (D65): a future scheduler may move a request to another thread
// between two requests without the handler noticing.

// WorkerPool leases the scratch an application configured with
// `App.worker_state`. The factory runs only when every idle slot is taken, so the
// pool grows to the peak number of concurrent requests and no further.
struct WorkerPool {
mut:
	lock    sync.Mutex
	factory fn () voidptr = unsafe { nil }
	idle    []voidptr
}

// set records the factory. It is written once, before the first request, and read
// without the lock afterwards, so it must not change while requests are running.
fn (mut p WorkerPool) set(factory fn () voidptr) {
	p.factory = factory
}

// lease returns a slot for one request. An application without a factory pays
// nothing: the check comes before the lock and returns a nil slot.
fn (mut p WorkerPool) lease() voidptr {
	if p.factory == unsafe { nil } {
		return unsafe { nil }
	}
	p.lock.lock()
	defer {
		p.lock.unlock()
	}
	if p.idle.len > 0 {
		return p.idle.pop()
	}
	return p.factory()
}

// release returns a slot to the pool. A nil slot is the no-factory case and is
// ignored, so the dispatcher needs no branch of its own.
fn (mut p WorkerPool) release(slot voidptr) {
	if isnil(slot) {
		return
	}
	p.lock.lock()
	defer {
		p.lock.unlock()
	}
	p.idle << slot
}

// worker_state returns the scratch slot leased for this request, cast to `T`.
// The slot is created by the factory passed to `App.worker_state` and belongs to
// this request alone until it returns, so a handler needs no lock around it. It
// is valid only inside the request: after the response is built the slot goes back
// to the pool and another request may own it, so a retained `&Ctx` panics instead
// of handing out someone else's state.
//
// `T` must be the type the factory returns. Like `app[T]()`, the cast is not
// checked at runtime — there is one slot per worker, not a keyed store, so a type
// tag would cost a string comparison on every access to catch a mistake the first
// test already catches.
//
//	app.worker_state(fn () voidptr { return voidptr(&Buf{}) })
//	// in a handler
//	buf := c.worker_state[Buf]()
//	buf.reset()
pub fn (c &Ctx) worker_state[T]() &T {
	c.req.check_alive('worker_state')
	if isnil(c.req.worker_ptr) {
		panic('vix: worker_state[${typeof[T]().name}]() called on a context with no leased slot; configure one with App.worker_state')
	}
	return unsafe { &T(c.req.worker_ptr) }
}
