module vix

// App is one application: the router, the pointer to the user's own struct, the
// closure that keeps that struct reachable and the deployment settings. It must
// be created with `new`; `listen` and `configure` set the settings and `run`
// serves the application through a server adapter.
@[heap]
pub struct App {
mut:
	router    Router
	app_raw   voidptr
	keepalive fn () = unsafe { nil }
	opts      Options
}

// new returns an application whose handler state is the user's struct, reachable
// from a handler as `ctx.app[T]()`. The pointer is stored and anchored by a
// closure, so the garbage collector keeps the struct alive even when the caller
// holds only the `App`; the struct itself must be `@[heap]`.
pub fn new[A](app &A) &App {
	return &App{
		app_raw:   voidptr(app)
		router:    new_router()
		keepalive: fn [app] [A]() {}
	}
}

// routes registers the routes of the application. The closure returns an error,
// so a bad registration — a duplicate route, a path without a leading slash, an
// unknown pipeline — is reported to the caller instead of panicking:
//
//	app := vix.new(&State{db: db})
//	app.routes(fn [users] (mut r vix.Router) ! {
//		r.get('/users', users.index)!
//	})!
pub fn (mut a App) routes(f fn (mut r Router) !) ! {
	f(mut a.router)!
}

// configure sets deployment settings in code and returns the app, so the
// bootstrap reads top to bottom. A field left at its unset value — an empty
// address, no worker count, no timeout, `none` for `env` and `reuse_ctx` — is
// ignored, so `configure` and `listen` can be called in either order.
// Whatever is still unset when `run` starts is taken from the environment, and a
// value written here always wins over it.
//
//	app.configure(workers: 4).listen(':8080')
pub fn (mut a App) configure(opts Options) &App {
	if opts.addr != '' {
		a.opts.addr = opts.addr
	}
	if opts.env != none {
		a.opts.env = opts.env
	}
	if opts.workers != 0 {
		a.opts.workers = opts.workers
	}
	if opts.reuse_ctx != none {
		a.opts.reuse_ctx = opts.reuse_ctx
	}
	if opts.shutdown_timeout != 0 {
		a.opts.shutdown_timeout = opts.shutdown_timeout
	}
	return a
}

// listen sets the address the server binds to and returns the app. It is
// `configure` for the address alone, and the address written here wins over
// `VIX_ADDR`.
pub fn (mut a App) listen(addr string) &App {
	return a.configure(Options{ addr: addr })
}

// run serves the application with `server` and returns when the adapter stops.
// The settings are resolved from the environment here, after the values written
// in code, and handed to the adapter; the adapter owns the transport, so its own
// configuration is the constructor's job:
//
//	app.listen(':8080').run(fast.new())!
pub fn (mut a App) run(server Server) ! {
	a.opts = a.opts.from_env()!
	// The interface methods are mutable, and a mutable method cannot be called on
	// an immutable binding.
	mut adapter := server
	return adapter.run(a, a.opts)
}

// serve is the entry point of every adapter: it resolves the method, matches the
// path, runs the chain registered for that route and renders whatever the chain
// returns. The caller owns the `RawRequest`, so it must stay alive and unmodified
// until the response is built; a request the router cannot match is rendered as
// a 404 or a 405, never as an error the adapter has to handle.
//
// The in-process test client and the transport adapters both go through here, so
// a test exercises the same dispatch a socket does.
pub fn (a &App) serve(raw &RawRequest) Response {
	mut c := Ctx{}
	return a.serve_into(mut c, raw)
}

// serve_into is `serve` for a caller that owns the context: it resets `c`, points
// it at `raw` and marks it expired once the response is built, so a retained
// `&Ctx` cannot read request data that the adapter has already reused. An adapter
// with `reuse_ctx` on keeps one `Ctx` per worker and passes it here; correctness
// must not depend on whether it does (D18).
pub fn (a &App) serve_into(mut c Ctx, raw &RawRequest) Response {
	c.reset()
	c.app_raw = a.app_raw
	c.raw = raw
	response := a.dispatch_into(mut c, raw)
	c.expired = true
	return response
}

// dispatch_into is the match-and-render half of `serve_into`, split out so the
// expiry mark is set in exactly one place.
fn (a &App) dispatch_into(mut c Ctx, raw &RawRequest) Response {
	method := method_from(raw.method.bytestr()) or {
		return render(fail(status: 405, code: 'method_not_allowed', message: err.msg()),
			RenderOpts{})
	}
	c.method = method
	c.params.clear()
	result := a.router.trie.match(method, raw.path)
	match result.kind {
		.hit {
			entry := a.router.routes[result.handler]
			c.route = entry.path
			if entry.has_params {
				extract_params(entry.segments, raw.path, mut c.params)
			}
			return entry.handler(mut c) or { render(err, RenderOpts{}) }
		}
		.method_not_allowed {
			allowed := result.allowed.join(', ')
			return render(fail(
				status:  405
				code:    'method_not_allowed'
				message: 'route does not accept ${method.str()}'
			),
				RenderOpts{}).header(.allow, allowed)
		}
		.not_found {
			return render(fail(
				status:  404
				code:    'not_found'
				message: 'no route for ${raw.path.bytestr()}'
			),
				RenderOpts{})
		}
	}
}
