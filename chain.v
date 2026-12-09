module vix

// Handler is one request handler: it mutates the request context, which carries
// the status, the headers and the body, and returns an error when it cannot
// produce a response. A handler is the end of a middleware chain.
//
// A controller method is a handler once its receiver type is `@[heap]`, which is
// what lets a bound `&self` method value leave the function that created it:
//
//	@[heap]
//	struct Users {
//	mut:
//		db &Database
//	}
//
//	r.get('/users', users.show)!
//
// Without the attribute, register the same method through a closure instead — a
// workaround, not the recommended style:
//
//	r.get('/users', fn [users] (mut c Ctx) ! { users.show(mut c) })
pub type Handler = fn (mut c Ctx) !

// Middleware wraps a handler and returns the handler that runs in its place. A
// middleware that does not call `next` short-circuits the rest of the chain; one that
// calls it can rewrite the status, the headers and the body the inner layers left in
// the context, and can replace an error.
pub type Middleware = fn (h Handler) Handler

// compose wraps `h` in every middleware of `chain`, outermost first: `chain[0]` runs
// before `chain[1]`, and the chain unwinds in reverse on the way out. It must be called
// once at registration — each call builds one closure per middleware — and the result
// stored, never rebuilt per request.
pub fn compose(chain []Middleware, h Handler) Handler {
	mut out := h
	for i := chain.len - 1; i >= 0; i-- {
		out = chain[i](out)
	}
	return out
}

// before wraps a hook that runs before the handler and returns its error
// unchanged. It is one middleware layer: a failing hook stops the chain, and the hook
// never sees the handler's response or error. Post-processing, error rewriting and
// cleanup need a raw `Middleware`.
pub fn before(hook fn (mut c Ctx) !) Middleware {
	return fn [hook] (next Handler) Handler {
		return fn [hook, next] (mut c Ctx) ! {
			hook(mut c)!
			next(mut c)!
		}
	}
}
