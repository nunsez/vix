module middleware

import sync.stdatomic
import vix

// tag returns a middleware that appends `name` to the `X-Trace` response header.
// The header accumulates one value per level the request passed through, in the
// order the levels ran, so a single response shows the chain. A header the client
// reads is the cheapest way to see the order without a logger.
//
// The header is written before `next` and committed, so it is part of the answer
// rather than of the handler's attempt: an error render replaces the response the
// failed handler wrote and keeps a committed header.
pub fn tag(name string) vix.Middleware {
	return vix.middleware(fn [name] (next vix.Handler) vix.Handler {
		return fn [name, next] (mut c vix.Ctx) ! {
			c.resp.keep_header_custom('X-Trace', name) or {}
			next(mut c)!
		}
	})
}

// Counter counts the requests that pass through its middleware. A middleware with
// state is a struct, and the state is read by a handler through the same value, so
// the count is request-independent and the struct is `@[heap]` like any other
// long-lived controller.
@[heap]
pub struct Counter {
mut:
	seen u64
}

// new_counter returns a counter at zero.
pub fn new_counter() &Counter {
	return &Counter{}
}

// count returns how many requests the middleware has counted. The counter is
// updated from the goroutine that serves the request, so it is read and written
// with atomics and needs no lock.
pub fn (counter &Counter) count() u64 {
	return stdatomic.load_u64(&counter.seen)
}

// middleware returns the middleware that increments the counter. The count lives on
// the struct, so it outlives the request and a handler reports it.
pub fn (counter &Counter) middleware() vix.Middleware {
	return vix.middleware(fn [counter] (next vix.Handler) vix.Handler {
		return fn [counter, next] (mut c vix.Ctx) ! {
			stdatomic.add_u64(&counter.seen, 1)
			next(mut c)!
		}
	})
}
