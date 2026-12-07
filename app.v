module vix

// App is one application: the router, the pointer to the user's own struct and
// the closure that keeps that struct reachable. It must be created with `new`;
// `listen` and `run` arrive with the server interface.
pub struct App {
mut:
	router    Router
	app_raw   voidptr
	keepalive fn () = unsafe { nil }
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

// dispatch serves one request in process: it resolves the method, matches the
// path, runs the chain registered for it and renders whatever the chain returns.
// The adapter owns the `RawRequest`, so it must stay alive and unmodified until
// the response is built.
fn (mut a App) dispatch(raw &RawRequest) Response {
	mut c := Ctx{
		app_raw: a.app_raw
		raw:     raw
	}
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
