module vix

// Handler is one request handler: it mutates the request context and returns a
// response or an error. A handler is the end of a plug chain.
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
//	r.get('/users', fn [users] (mut c Ctx) !Response { return users.show(mut c) })
pub type Handler = fn (mut c Ctx) !Response

// Plug wraps a handler and returns the handler that runs in its place. A plug
// that does not call `next` short-circuits the rest of the chain; a plug that
// calls it can inspect or rewrite the result, including the error.
pub type Plug = fn (h Handler) Handler

// compose wraps `h` in every plug of `chain`, outermost first: `chain[0]` runs
// before `chain[1]`, and the plugs unwind in reverse on the way out. It must be
// called once at registration — each call builds one closure per plug — and the
// result stored, never rebuilt per request.
pub fn compose(chain []Plug, h Handler) Handler {
	mut out := h
	for i := chain.len - 1; i >= 0; i-- {
		out = chain[i](out)
	}
	return out
}

// before wraps a hook that runs before the handler and returns its error
// unchanged. It is one plug layer: a failing hook stops the chain, and the hook
// never sees the handler's response or error. Post-processing, error rewriting
// and cleanup need a raw `Plug`.
pub fn before(hook fn (mut c Ctx) !) Plug {
	return fn [hook] (next Handler) Handler {
		return fn [hook, next] (mut c Ctx) !Response {
			hook(mut c)!
			return next(mut c)
		}
	}
}
