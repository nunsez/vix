module vix

import os
import sync.stdatomic
import time

// signal_poll_interval is how often the watcher asks whether a termination
// signal arrived. A signal handler runs in a signal context, where only an
// atomic store is safe, so it raises a flag and the watcher does the shutdown.
const signal_poll_interval = 10 * time.millisecond

// drain_poll_interval is how often the shutdown wait asks whether the last
// in-flight request has finished.
const drain_poll_interval = 1 * time.millisecond

// App is one application: the router, the pointer to the user's own struct, the
// closure that keeps that struct reachable, the deployment settings, the request
// limits and the error hooks. It must be created with `new`; `listen` and
// `configure` set the settings, `error_handler` and `on_status` set the hooks, and
// `run` serves the application through a server adapter.
@[heap]
pub struct App {
mut:
	router    Router
	app_raw   voidptr
	keepalive fn () = unsafe { nil }
	opts      Options
	limits    Limits // resolved once, so a request reads no defaults
	workers   WorkerPool
	inflight  u64 // concurrency slots in use, changed with atomics
	stopping  u64 // 1 once a shutdown started; new requests are refused
	signaled  u64 // 1 once a termination signal arrived
	running   u64 // 1 while `run` serves, read by the signal watcher
	serving   u64 // 1 between `run` taking the adapter and releasing it
	env       Env // resolved run mode, read by the error renderer
	server    Server
	on_signal os.SignalHandler                = unsafe { nil }
	prev_term os.SignalHandler                = unsafe { nil }
	prev_int  os.SignalHandler                = unsafe { nil }
	error_fn  fn (mut Ctx, IError) Response   = unsafe { nil }
	status_fn fn (mut Ctx, Response) Response = unsafe { nil }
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

// error_handler sets the function that renders a failure and returns the app, so
// the bootstrap reads top to bottom. It replaces the built-in renderer for every
// error the dispatcher produces — a handler error, a limit violation, a 404, a 405
// and a recovered panic — and a panic inside the hook itself is logged and falls
// back to the built-in renderer instead of escaping:
//
//	app.error_handler(fn (mut c vix.Ctx, err IError) vix.Response {
//		return vix.text(err.msg()).status(500)
//	})
//
// The context is mutable, so the hook reads the request the way a plug does —
// `c.header(.accept)`, `c.param('id')` — and a header lookup materializes the
// header slice only if the hook asks for it. A hook that wants the status an
// `HttpError` carries recovers it with `err is vix.HttpError`.
pub fn (mut a App) error_handler(f fn (mut c Ctx, err IError) Response) &App {
	a.error_fn = f
	return a
}

// on_status sets the function that sees every response before it leaves the
// application and returns the app. It runs once per request — for a handler
// response, a rendered error, a 404, a 405 and a limit rejection — and its result
// is what the adapter writes, so it is the place for a header every response
// carries. A panic inside the hook is logged and the response it was given is
// kept:
//
//	app.on_status(fn (mut c vix.Ctx, resp vix.Response) vix.Response {
//		return resp.header_custom('X-Request-ID', c.header_custom('X-Request-ID'))
//	})
//
// Like `error_handler`, the context is mutable: a response header derived from the
// request is the reason the hook exists.
pub fn (mut a App) on_status(f fn (mut c Ctx, resp Response) Response) &App {
	a.status_fn = f
	return a
}

// worker_state sets the factory that creates the per-worker scratch a handler
// reads through `ctx.worker_state[T]()`, and returns the app. One slot is leased
// for the duration of a request and returned when it ends, so two concurrent
// requests never share one and a handler needs no lock around it. The pool grows
// to the peak number of concurrent requests and stops there; an application that
// never calls this pays nothing for the feature.
//
// The factory runs on the request path, under the pool lock, only when every idle
// slot is taken, so it allocates and does nothing else. Configure it before `run`:
//
//	app.worker_state(fn () voidptr { return voidptr(&Buf{}) })
//
// The slot is request-scoped, not process-scoped: an application that needs a
// cache shared by every request keeps it in the struct passed to `vix.new`.
pub fn (mut a App) worker_state(factory fn () voidptr) &App {
	a.workers.set(factory)
	return a
}

// run serves the application with `server` and returns when the adapter stops.
// The settings are resolved from the environment here, after the values written
// in code, and handed to the adapter; the adapter owns the transport, so its own
// configuration is the constructor's job:
//
//	app.listen(':8080').run(fast.new())!
//
// `run` also handles `SIGTERM` and `SIGINT`: the signal raises a flag, a watcher
// goroutine calls `stop`, and the adapter is told to stop accepting while the
// in-flight requests finish. A shutdown that outlives `shutdown_timeout` is
// logged, not fatal — the adapter has already been told to stop.
pub fn (mut a App) run(server Server) ! {
	a.opts = a.opts.from_env()!
	a.opts.limits = a.limits
	a.opts.shutdown_timeout = a.opts.shutdown_limit()
	a.env = a.opts.env or { Env.dev }
	a.server = server
	stdatomic.store_u64(&a.signaled, 0)
	a.install_signals()!
	stdatomic.store_u64(&a.serving, 1)
	stdatomic.store_u64(&a.running, 1)
	defer {
		stdatomic.store_u64(&a.serving, 0)
		stdatomic.store_u64(&a.running, 0)
		a.restore_signals()
		// A shutdown that already started has had its wait; a second one here would
		// give a stuck request another full timeout.
		if stdatomic.load_u64(&a.stopping) == 0 {
			a.drain() or { eprintln('${err_prefix}shutdown: ${err.msg()}') }
		}
	}
	app := &a
	spawn watch_signals(app)
	// The interface methods are mutable, and a mutable method cannot be called on
	// an immutable binding.
	mut adapter := server
	return adapter.run(a, a.opts)
}

// stop starts a graceful shutdown and waits for the requests already running. New
// requests are refused with a 503 from the moment it starts, the adapter is told
// to stop accepting, and `run` returns once the adapter does. The wait is bounded
// by `shutdown_timeout`; a second call only waits. A call before `run` has no
// adapter to stop and returns after the in-flight requests finish.
//
// It is safe to call from any goroutine, and it is what a signal watcher and a
// health endpoint use.
pub fn (mut a App) stop() ! {
	mut failure := ?IError(none)
	if stdatomic.compare_and_swap_u64(&a.stopping, 0, 1) && stdatomic.load_u64(&a.serving) != 0 {
		mut adapter := a.server
		adapter.shutdown() or { failure = err }
	}
	a.drain()!
	if err := failure {
		return err
	}
}

// install_signals registers the termination handlers. The handler only raises an
// atomic flag: a signal context allows nothing else, and the watcher goroutine
// turns the flag into a `stop`. The closure is kept in `on_signal`, so it stays
// alive for as long as the adapter is running.
fn (mut a App) install_signals() ! {
	app := &a
	handler := fn [app] (_ os.Signal) {
		stdatomic.store_u64(&app.signaled, 1)
	}
	prev_term := os.signal_opt(.term, handler)!
	prev_int := os.signal_opt(.int, handler) or {
		os.signal_opt(.term, prev_term) or {}
		return err
	}
	// The field takes ownership only after both handlers are replaced: the OS still
	// points at the previous closure until then, and V frees a closure as soon as
	// nothing references it.
	a.on_signal = handler
	a.prev_term = prev_term
	a.prev_int = prev_int
}

// restore_signals puts back the handlers `install_signals` replaced, so a second
// `run` — or the process after `run` returns — keeps the default disposition.
fn (mut a App) restore_signals() {
	os.signal_opt(.term, a.prev_term) or {}
	os.signal_opt(.int, a.prev_int) or {}
}

// watch_signals turns the flag a termination signal raises into a shutdown. It
// polls, because a signal context cannot wait on a lock or a channel, and it
// exits when `run` returns so an application that stops on its own leaves no
// goroutine behind.
fn watch_signals(app &App) {
	for stdatomic.load_u64(&app.running) != 0 {
		if stdatomic.load_u64(&app.signaled) != 0 {
			app.stop() or { eprintln('${err_prefix}shutdown: ${err.msg()}') }
			return
		}
		time.sleep(signal_poll_interval)
	}
}

// drain waits until no request is in flight, bounded by `shutdown_timeout`. A
// request that is still running at the deadline is reported, not waited for: the
// process is about to exit either way, and an unbounded wait would hang it.
fn (a &App) drain() ! {
	deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
	for {
		left := stdatomic.load_u64(&a.inflight)
		if left == 0 {
			return
		}
		if time.sys_mono_now() >= deadline {
			return vix_error('shutdown timed out with ${left} requests in flight')
		}
		time.sleep(drain_poll_interval)
	}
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
// A request that violates a limit never reaches the chain: an oversized body is a
// 413, an oversized header block or too many headers is a 431, a request that
// finds every concurrency slot taken a 503 and a request that outlives its
// deadline a 504. Every limit is checked here, before the match, and the error is
// rendered by the same renderer as any other failure.
//
// A request that reaches the chain also leases one worker slot for the handler
// and returns it before the response hooks run, so `ctx.worker_state` is valid
// exactly where the handler runs. The lease and the call are one guarded region,
// so a panicking slot factory is a 500 like any other failure.
//
// A request that arrives after `stop` started is refused with a 503 without
// touching the chain, and a panic anywhere below this point is rendered as a 500
// instead of reaching the adapter. Every response, on every path, passes through
// the `on_status` hook once.
pub fn (a &App) serve_into(mut c Ctx, raw &RawRequest) Response {
	c.reset()
	c.app_raw = a.app_raw
	c.raw = raw
	mut response := Response{}
	if stdatomic.load_u64(&a.stopping) != 0 {
		response = a.fail_response(mut c, fail(
			status:  503
			code:    'shutting_down'
			message: 'server is shutting down'
		))
	} else {
		limits := a.limits
		count := if raw.header_count > 0 { raw.header_count } else { header_count(raw.headers) }
		if err := limits.headers_error(count, raw.headers.len) {
			response = a.fail_response(mut c, err)
		} else if err := limits.body_error(i64(raw.body.len)) {
			response = a.fail_response(mut c, err)
		} else if !a.acquire(limits.max_concurrent) {
			response = a.fail_response(mut c, limits.busy_error())
		} else {
			c.deadline = time.sys_mono_now() + u64(limits.request_timeout)
			a.dispatch_guarded(mut c, raw, &response)
			// The slot is returned in a straight line, next to the concurrency slot and
			// for the same reason: the panic guard above never lets an unwind past it. A
			// factory that panicked left `worker_raw` nil, so the release is a no-op and
			// the concurrency slot is still returned.
			mut workers := &a.workers
			workers.release(c.worker_raw)
			c.worker_raw = unsafe { nil }
			a.release()
		}
	}
	// The hook gets its own copy of the response, so a hook that panics leaves the
	// original in place; a request without a hook pays no copy.
	if a.status_fn != unsafe { nil } {
		mut hooked := response
		a.status_guarded(mut c, response, &hooked)
		response = hooked
	}
	// The expiry mark is set on the single path out of the function, after the
	// hooks, so a retained `&Ctx` can never read reused request data. Every call
	// below this point is under its own recover frame, so no panic skips it.
	c.expired = true
	return response
}

// dispatch_guarded leases the worker slot, then runs the match and the chain,
// under the one recover frame of a request. `recover()` must be called directly
// in a defer block, and a function that recovers returns the zero value of its
// result type, so the response is written through a pointer instead of returned.
// A panic that reaches here is logged with the request identity and rendered as a
// 500: the adapter sees a normal response, and the concurrency slot is still
// released by the caller.
//
// The lease is inside the frame because the factory is user code: a factory that
// panics must not escape to the adapter, which does not recover, and must not cost
// the request its concurrency slot.
fn (a &App) dispatch_guarded(mut c Ctx, raw &RawRequest, out &Response) {
	defer {
		if msg := recover() {
			unsafe {
				*out = a.panic_response(mut c, msg)
			}
		}
	}
	mut workers := &a.workers
	c.worker_raw = workers.lease()
	mut response := a.dispatch_into(mut c, raw)
	if c.timed_out() {
		response = a.fail_response(mut c, a.limits.timeout_error())
	}
	unsafe {
		*out = response
	}
}

// status_guarded applies the `on_status` hook under its own recover frame: a hook
// that panics is logged and the response it was given is kept, because a
// post-processing failure must not turn a 200 into an empty one. `out` starts as
// the unmodified response for exactly that case.
fn (a &App) status_guarded(mut c Ctx, response Response, out &Response) {
	if a.status_fn == unsafe { nil } {
		return
	}
	defer {
		if msg := recover() {
			eprintln('${err_prefix}on_status panicked: ${msg}')
		}
	}
	unsafe {
		*out = a.status_fn(mut c, response)
	}
}

// fail_response renders a failure: the `error_handler` hook when one is set and
// the built-in renderer otherwise. The hook runs under its own recover frame, so a
// panicking error handler is logged and the built-in body is what the client gets.
fn (a &App) fail_response(mut c Ctx, err IError) Response {
	opts := RenderOpts{
		accept: c.header(.accept)
		env:    a.env
	}
	if a.error_fn == unsafe { nil } {
		return render(err, opts)
	}
	// The built-in body is rendered first and kept if the hook panics.
	mut out := render(err, opts)
	a.error_guarded(mut c, err, &out)
	return out
}

// error_guarded calls the `error_handler` hook inside a recover frame. `out` holds
// the built-in body before the call, so a panicking hook leaves it in place.
fn (a &App) error_guarded(mut c Ctx, err IError, out &Response) {
	defer {
		if msg := recover() {
			eprintln('${err_prefix}error_handler panicked: ${msg}')
		}
	}
	unsafe {
		*out = a.error_fn(mut c, err)
	}
}

// panic_response turns a recovered panic into a 500. V's `recover()` returns only
// the message, so the log line carries the request identity instead of a stack
// trace: the method and the route pattern say where the panic happened.
fn (a &App) panic_response(mut c Ctx, msg string) Response {
	eprintln('${err_prefix}panic on ${c.method().str()} ${c.route()}: ${msg}')
	return a.fail_response(mut c, fail(
		status:  500
		code:    'internal'
		message: msg
	))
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

// allow_value builds the `Allow` value of a 405 and of an automatic OPTIONS: the
// methods the path accepts in enum order, plus OPTIONS itself, which the
// dispatcher answers whether or not a handler was registered for it. A path that
// already has an OPTIONS route lists it once.
fn allow_value(allowed []string) string {
	if allowed.len == 0 {
		return 'OPTIONS'
	}
	joined := allowed.join(', ')
	if allowed.last() == 'OPTIONS' {
		return joined
	}
	return joined + ', OPTIONS'
}

// dispatch_into is the match-and-render half of `serve_into`. The request limits
// are already applied by the caller, so this function only resolves the method,
// matches the path and runs the chain of the route that matched.
fn (a &App) dispatch_into(mut c Ctx, raw &RawRequest) Response {
	method := method_from(raw.method.bytestr()) or {
		return a.fail_response(mut c, fail(
			status:  405
			code:    'method_not_allowed'
			message: err.msg()
		))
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
			return entry.handler(mut c) or { a.fail_response(mut c, err) }
		}
		.method_not_allowed {
			allow := allow_value(result.allowed)
			// OPTIONS is answered for every path the router knows, so a client never
			// has to register a handler that only repeats `Allow`.
			if method == .options {
				return Response{
					status: 204
				}.header(.allow, allow)
			}
			return a.fail_response(mut c, fail(
				status:  405
				code:    'method_not_allowed'
				message: 'route does not accept ${method.str()}'
			)).header(.allow, allow)
		}
		.not_found {
			return a.fail_response(mut c, fail(
				status:  404
				code:    'not_found'
				message: 'no route for ${raw.path.bytestr()}'
			))
		}
	}
}
