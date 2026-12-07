module vix

import sync.stdatomic
import time

// App is one application: the router, the pointer to the user's own struct, the
// closure that keeps that struct reachable, the deployment settings and the
// request limits. It must be created with `new`; `listen` and `configure` set the
// settings and `run` serves the application through a server adapter.
@[heap]
pub struct App {
mut:
	router    Router
	app_raw   voidptr
	keepalive fn () = unsafe { nil }
	opts      Options
	limits    Limits // resolved once, so a request reads no defaults
	inflight  u64    // concurrency slots in use, changed with atomics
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
		limits:    Limits{}.resolved()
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
// address, no worker count, no timeout, `none` for `env` and `reuse_ctx`, a zero
// limit — is ignored, so `configure` and `listen` can be called in either order
// and several `configure` calls accumulate.
// Whatever is still unset when `run` starts is taken from the environment, and a
// value written here always wins over it.
//
//	app.configure(workers: 4).listen(':8080')
//	app.configure(limits: Limits{max_body_size: 8 << 20})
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
	a.opts.limits = a.opts.limits.merged(opts.limits)
	a.limits = a.opts.limits.resolved()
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
	a.opts.limits = a.limits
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
// it at `raw`, enforces the request limits and marks it expired once the response
// is built, so a retained `&Ctx` cannot read request data that the adapter has
// already reused. An adapter with `reuse_ctx` on keeps one `Ctx` per worker and
// passes it here; correctness must not depend on whether it does (D18).
//
// A request that violates a limit never reaches the chain: an oversized header
// block or too many headers is a 431, a request that finds every concurrency slot
// taken a 503 and a request that outlives its deadline a 504. The body limit needs
// the matched route, so it is checked in the dispatch; the error is rendered by
// the same renderer as any other failure.
pub fn (a &App) serve_into(mut c Ctx, raw &RawRequest) Response {
	c.reset()
	c.app_raw = a.app_raw
	c.raw = raw
	// The expiry mark is set on every path out of this function, including the
	// limit rejections, so a retained `&Ctx` can never read reused request data.
	defer {
		c.expired = true
	}
	limits := a.limits
	count := if raw.header_count > 0 { raw.header_count } else { header_count(raw.headers) }
	if err := limits.headers_error(count, raw.headers.len) {
		return render(err, RenderOpts{})
	}
	if !a.acquire(limits.max_concurrent) {
		return render(limits.busy_error(), RenderOpts{})
	}
	// The slot is returned on every path out of the function after the acquire, so
	// an early return or a recovered panic cannot leak one.
	defer {
		a.release()
	}
	c.deadline = time.sys_mono_now() + u64(limits.request_timeout)
	mut response := a.dispatch_into(mut c, raw)
	if c.timed_out() {
		response = render(limits.timeout_error(), RenderOpts{})
	}
	return response
}

// check_body_size returns the error a body of `length` bytes violates for the route
// that `method` and `path` match, or none. An adapter calls it after parsing the
// request line and before reading the body, so a body above the limit of the
// matched route is rejected instead of buffered; a path that matches no route gets
// the application limit. The match it needs is why only a declared length above
// the application limit is worth asking about.
pub fn (a &App) check_body_size(method []u8, path []u8, length i64) ?HttpError {
	resolved := method_from(method.bytestr()) or {
		return a.limits.body_error(length, a.limits.max_body_size)
	}
	return a.limits.body_error(length, a.matched_body_limit(a.router.trie.match(resolved,
		path)))
}

// matched_body_limit resolves the body limit a match is held to: the route's own
// when it raised it, and the application limit for a route that kept it and for a
// path that matches nothing.
fn (a &App) matched_body_limit(result MatchResult) i64 {
	if result.kind == .hit {
		route_max := a.router.routes[result.handler].max_body_size
		if route_max > 0 {
			return route_max
		}
	}
	return a.limits.max_body_size
}

// acquire takes one concurrency slot, or reports that every slot is busy. It is
// two atomic operations instead of a lock and a queue, so a request that finds
// the server full gets its 503 immediately instead of waiting behind the others;
// the count may overshoot the limit for the moment the rejected request needs to
// put its slot back, and no request is ever admitted past the limit.
fn (a &App) acquire(max int) bool {
	taken := stdatomic.add_u64(&a.inflight, 1) - 1
	if taken >= u64(max) {
		stdatomic.sub_u64(&a.inflight, 1)
		return false
	}
	return true
}

// release returns the concurrency slot acquire took.
fn (a &App) release() {
	stdatomic.sub_u64(&a.inflight, 1)
}

// dispatch_into is the match-and-render half of `serve_into`. The body limit is
// checked here rather than before the match, because the limit belongs to the
// route: an upload route raises it, and a request that matches nothing gets the
// application limit.
fn (a &App) dispatch_into(mut c Ctx, raw &RawRequest) Response {
	method := method_from(raw.method.bytestr()) or {
		return render(fail(status: 405, code: 'method_not_allowed', message: err.msg()),
			RenderOpts{})
	}
	c.method = method
	c.params.clear()
	result := a.router.trie.match(method, raw.path)
	if err := a.limits.body_error(i64(raw.body.len), a.matched_body_limit(result)) {
		return render(err, RenderOpts{})
	}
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
