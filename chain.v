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

// Layer wraps a handler and returns the handler that runs in its place. A layer
// that does not call `next` short-circuits the rest of the chain; one that calls it
// can rewrite the status, the headers and the body the inner layers left in the
// context, and can replace an error.
pub type Layer = fn (h Handler) Handler

// Middleware builds a Layer for the application it is installed on. `App.use`,
// `Group.use`, `Router.pipeline` and route middleware call the factory once at
// registration with the application that owns the chain, so a middleware can
// register request scratch or read application settings before serving starts.
pub type Middleware = fn (app &App) Layer

// middleware wraps a Layer that needs no application into a Middleware.
pub fn middleware(layer Layer) Middleware {
	return fn [layer] (_app &App) Layer {
		return layer
	}
}

// compose wraps `h` in every middleware of `chain`, outermost first: `chain[0]`
// runs before `chain[1]`, and the chain unwinds in reverse on the way out. Each
// middleware factory is called once with `app`; the result must be stored, never
// rebuilt per request.
pub fn compose(chain []Middleware, app &App, h Handler) Handler {
	mut layers := []Layer{cap: chain.len}
	for mw in chain {
		layers << mw(app)
	}
	return compose_layers(layers, h)
}

// compose_layers wraps `h` in every already resolved layer of `chain`, outermost
// first. It is the stateless composition step: it takes no application and does
// not call middleware factories, so callers that already hold layers can compose
// a chain without an `App`.
pub fn compose_layers(chain []Layer, h Handler) Handler {
	mut out := h
	for i := chain.len - 1; i >= 0; i-- {
		out = chain[i](out)
	}
	return out
}

// before wraps a hook that runs before the handler and returns its error
// unchanged. It is one middleware layer: a failing hook stops the chain, and the hook
// never sees the handler's response or error. Post-processing, error rewriting and
// cleanup need a raw `Layer`, wrapped with `middleware`.
pub fn before(hook fn (mut c Ctx) !) Middleware {
	return middleware(fn [hook] (next Handler) Handler {
		return fn [hook, next] (mut c Ctx) ! {
			hook(mut c)!
			next(mut c)!
		}
	})
}
