module vix

import os
import sync
import sync.stdatomic
import time
import vix.internal.cpu
import vix.pool

// drain_poll_interval is how often a shutdown wait asks whether the last request
// or the last detached handler has finished.
const drain_poll_interval = 1 * time.millisecond

// App is one application: the router, the pointer to the user's own struct, the
// closure that keeps that struct reachable, the deployment settings, the request
// limits and the error hooks. It must be created with `new`; `configure` sets
// the settings, `error_handler`, `on_status` and `on_panic` set the hooks, and
// `run` serves the application through a server adapter.
@[heap]
pub struct App {
mut:
	router         Router
	chain          Handler = unsafe { nil }
	global         []Layer
	user_state_ptr voidptr
	keepalive      fn () = unsafe { nil }
	opts           Options
	// head_to_get is the resolved `Options.head_to_get`: true unless the
	// application explicitly disabled the HEAD-to-GET fallback.
	head_to_get bool = true
	limits      Limits        // resolved once, so a request reads no defaults
	multipart   MultipartOpts // resolved once, so the parser reads no defaults
	// trusted is the compiled `Options.trusted_proxy`: parsed once when it is
	// configured, so a request compares bytes instead of splitting a string.
	trusted []TrustedNet
	// trusted_err is the first entry that did not parse. It is kept instead of
	// returned, because `configure` has no error to return; `run` fails on it, and
	// until then an empty `trusted` list means "trust nobody", so a broken setting
	// fails closed instead of spoofing.
	trusted_err       string
	scratch_factories []fn () Resettable
	// worker_pool is the pool phase 18 adds: a handler submits a blocking job to it
	// and `stop` closes it under the same deadline as the rest of the shutdown. It
	// is nil until `App.pool` creates it.
	worker_pool &pool.Pool = unsafe { nil }
	// service_list is the background services registered with `App.services`.
	// started_services is how many of them `run` started, so a stop before `run`
	// or after a failed start never calls `stop` on a service that did not start.
	// service_mu serializes starting a service against a concurrent shutdown, so a
	// service cannot start after `stop_services` has passed it.
	service_list     []Service
	service_mu       sync.Mutex
	started_services int
	stopping         u64 // 1 once a shutdown started; new requests are refused
	signaled         u64 // 1 once a termination signal arrived
	// signal_pipe wakes the watcher: the handler writes one byte into it and the
	// watcher blocks on the read end, so an idle process wakes no timer. The
	// watcher owns the read end and `restore_signals` closes the write end.
	signal_pipe os.Pipe
	serving     u64 // 1 between `run` taking the adapter and releasing it
	// stopped is 1 once the shutdown a `stop` started has finished. `run` waits
	// for it before it returns: a process that exits while the shutdown is still
	// closing connections is a promise the caller was given and did not get.
	stopped u64
	env     Env // resolved run mode, read by the error renderer
	// servers are the listeners registered by run. One App may serve several:
	// a plaintext port and a TLS port share the router, limits and hooks.
	servers []Server
	// hub_loop is the optional event loop of phase 9, opaque to the core: the
	// platform glue in `app_hub_bsd.v`/`app_hub_linux.v` owns the `hub.Pool` and
	// fills the three calls. It is nil until `hub` creates it, and `run` starts it
	// before the adapter accepts.
	hub_loop   voidptr             = unsafe { nil }
	hub_run    fn (voidptr) !      = unsafe { nil }
	hub_stop   fn (voidptr)        = unsafe { nil }
	hub_close  fn (voidptr)        = unsafe { nil }
	hub_resize fn (voidptr, int) ! = unsafe { nil }
	hub_auto   bool
	// hub_keepalive anchors the loop: `hub_loop` is a `voidptr`, which the
	// collector does not trace, so the closure that captures the real handle is
	// what keeps it alive, the same way `keepalive` anchors the user state.
	hub_keepalive fn () = unsafe { nil }
	hub_running   u64 // 1 while the hub thread serves, changed with atomics
	on_signal     os.SignalHandler     = unsafe { nil }
	prev_term     os.SignalHandler     = unsafe { nil }
	prev_int      os.SignalHandler     = unsafe { nil }
	error_fn      fn (mut Ctx, IError) = unsafe { nil }
	status_fns    []fn (mut Ctx)
	panic_fn      fn (mut Ctx, string) = unsafe { nil }
	// shutdown_mu serializes the one shutdown that closes the adapter, drains the
	// requests and closes the pool, so a concurrent stop and a returning run cannot
	// run `settle` twice or observe `stopped` before the work is done.
	shutdown_mu  sync.Mutex
	shutdown_err string
	// detached_mu guards detached_conns, which is touched only when a handler
	// detaches a connection and when a shutdown closes the set.
	detached_mu    sync.Mutex
	detached_conns map[u64]DetachedConn
	next_detached  u64 // the id of the last registration, guarded by detached_mu
}

// require_no_prealloc rejects the V `-prealloc` flag at compile time. The flag
// makes V hand out preallocated blocks that cannot be released by the framework's
// explicit release paths, so vix does not support it.
fn require_no_prealloc() {
	$if prealloc {
		$compile_error('vix: -prealloc is not supported; build without -prealloc')
	}
}

// new returns an application whose handler state is the user's struct, reachable
// from a handler as `ctx.app[T]()`. The pointer is stored and anchored by a
// closure, so the garbage collector keeps the struct alive even when the caller
// holds only the `App`; the struct itself must be `@[heap]`.
pub fn new[A](app &A) &App {
	require_no_prealloc()
	mut a := &App{
		user_state_ptr: voidptr(app)
		router:         new_router()
		keepalive:      fn [app] [A]() {}
		limits:         Limits{}.resolved()
		multipart:      MultipartOpts{}.resolved()
		// A closed pipe, so a watcher started without a successful
		// `install_signals` reads EOF instead of descriptor 0.
		signal_pipe:    os.Pipe{
			read_fd:  -1
			write_fd: -1
		}
	}
	a.router.app = a
	a.compose_chain()
	return a
}

// check_open refuses a registration call once `run` has taken the adapter. The
// registration data is read on the request path without a lock, so mutating it
// while a worker runs would be a data race; `serving` is set before the adapter
// starts and cleared after it stops, and it is not read per request, so this guard
// costs nothing on the hot path.
fn (a &App) check_open(what string) {
	if stdatomic.load_u64(&a.serving) != 0 {
		panic('vix: ${what} while the server is running; register before run')
	}
}

// pool starts a worker pool owned by the application and returns it. A handler
// submits a blocking job — a mail, an image, a slow third-party call — to the pool and
// answers, so the request path never waits on it:
//
//	workers := app.pool(workers: 8)!
//	app.routes(fn [workers] (mut r Router) ! {
//		r.post('/signup', fn [workers] (mut c Ctx) ! {
//			workers.submit(fn [db, id] () ! {
//				db.send_welcome(id)!
//			}) or { return fail(status: 503, code: 'busy') }
//			c.resp.status(202)
//			c.resp.text('queued')
//		})!
//	})!
//
// One pool per application: a second call is an error, because two pools are two
// queues and two sets of workers nobody sized. `stop` closes the pool after the
// requests have drained, inside the same `shutdown_timeout`, and a job that outlives
// the deadline is reported instead of waited for.
pub fn (mut a App) pool(opts pool.PoolOpts) !&pool.Pool {
	a.check_open('App.pool')
	if !isnil(a.worker_pool) {
		return error('vix: App.pool was already called; an application owns one pool')
	}
	workers := pool.new(opts)!
	a.worker_pool = workers
	return workers
}

// services registers background services and returns the app, so the bootstrap
// reads top to bottom. `run` starts them in registration order before the
// adapters accept, and `stop` stops the started ones in reverse order inside the
// shared shutdown deadline, after the transport, detached connections and the hub
// have stopped and before the worker pool closes:
//
//	app.services(&jobs_runner, &metrics_poller)
//	app.run(http1.new(listen: [socket_server.tcp('', 8080)]))!
//
// Registration is refused once `run` has taken the adapter. Service names must be
// non-empty and unique; `run` fails before serving on a duplicate or empty name.
// A service whose `start` fails makes `run` fail; the services that already started
// are stopped.
pub fn (mut a App) services(list ...Service) &App {
	a.check_open('App.services')
	a.service_list << list
	return a
}

// validate_services checks the names before any service starts, so a duplicate or
// empty name is a startup error and never produces an ambiguous shutdown error.
fn (mut a App) validate_services() ! {
	mut seen := map[string]int{}
	for i in 0 .. a.service_list.len {
		mut service := a.service_list[i]
		name := service.name()
		if name.trim_space() == '' {
			return error('service #${i + 1} has an empty name')
		}
		if name in seen {
			return error("service #${i + 1} duplicates the name '${name}' of service #${seen[name] + 1}")
		}
		seen[name] = i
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
//
// It returns the app, so registration can be chained.
pub fn (mut a App) routes(f fn (mut r Router) !) !&App {
	a.check_open('App.routes')
	f(mut a.router)!
	return a
}

// use adds `mw` to the global chain, which wraps the whole dispatch: every request
// enters it, including a 404, a 405, the automatic `OPTIONS`, a limit rejection and
// a request refused during shutdown. The middleware factory is called once with
// this application, and the resulting layer is stored; later `use` calls recompose
// the chain from the stored layers without calling their factories again. The
// order of the calls is the nesting order: the first is the outermost.
//
// A `Router` alone has no dispatcher, so global middleware is registered on the
// `App` and not on a `Router`. It returns the app, so calls can be chained.
pub fn (mut a App) use(mw Middleware) &App {
	a.check_open('App.use')
	a.global << mw(a)
	a.compose_chain()
	return a
}

// compose_chain builds the global chain: the core recover frame, the per-request
// setup, then every middleware `App.use` added, around the terminal that enforces
// the limits and dispatches. It runs when the `App` is created and on every `use`,
// never per request.
fn (mut a App) compose_chain() {
	mut chain := []Layer{cap: a.global.len + 1}
	chain << a.core_setup()
	chain << a.global
	a.chain = compose_layers(chain, a.serve_terminal)
}

// path_for returns the absolute path of a named route, with every `{param}` and
// `{*rest}` placeholder filled from `params`. It is the same builder a handler
// calls, and it needs no request:
//
//	println(app.path_for(Route.user, {'id': '42'})!)   // /users/42
//
// Inside a handler call the context form, `c.path_for`, which needs no captured
// pointer:
//
//	fn show(mut c vix.Ctx) ! {
//		c.resp.redirect(c.path_for(Route.users, {})!)!
//	}
pub fn (a &App) path_for[T](name T, params map[string]string) !string {
	return a.router.path_for(name, params)
}

// route_for returns the route-table row of the named route, including any
// group prefix. It is the startup lookup a document generator uses.
pub fn (a &App) route_for[T](name T) !RouteInfo {
	return a.router.route_for(name)
}

// base_url returns the configured base URL of the application, or an empty
// string when none was configured.
pub fn (a &App) base_url() string {
	return a.opts.base_url
}

// route_table returns every registered route in registration order: the method, the
// pattern and the name. It is a read-only snapshot of the registration, so a
// project's route listing is a loop over it:
//
//	for r in app.route_table() {
//		println(r.str())
//	}
pub fn (a &App) route_table() []RouteInfo {
	return a.router.route_table()
}

// url_for returns `base_url` followed by the path of the named route, so the
// result is an absolute URL a client outside this request can follow — a link in
// an email, a webhook payload, a canonical tag. `base_url` comes from
// `Options.base_url` (or `VIX_BASE_URL`); without it, and for a value that is not
// an `http://` or `https://` origin, `url_for` is an error instead of a guess.
//
//	println(app.url_for(Route.user, {'id': '42'})!)   // https://api.example.com/users/42
pub fn (a &App) url_for[T](name T, params map[string]string) !string {
	base := a.opts.base_url
	if base == '' {
		return error('vix: url_for needs Options.base_url (or VIX_BASE_URL); use path_for for a path')
	}
	if !base.starts_with('http://') && !base.starts_with('https://') {
		return error('vix: base_url `${base}` must start with http:// or https://')
	}
	return base + a.router.path_for(name, params)!
}

// configure sets deployment settings in code and returns the app, so the
// bootstrap reads top to bottom. A field left at its unset value — an empty
// address, no base URL, no worker count, no timeout, `none` for `env`, a zero
// limit — is ignored, so `configure` can be called several times and the calls
// accumulate. `trusted_proxy` is optional: leaving it unset preserves the list,
// while an explicit empty slice clears it.
// Whatever is still unset when `run` starts is taken from the environment, and a
// value written here always wins over it.
//
//	app.configure(workers: 4)
//	app.configure(limits: Limits{max_body_size: 8 << 20})
pub fn (mut a App) configure(opts Options) &App {
	a.check_open('App.configure')
	if opts.env != none {
		a.opts.env = opts.env
	}
	if head_to_get := opts.head_to_get {
		a.head_to_get = head_to_get
	}
	if opts.workers != 0 {
		a.opts.workers = opts.workers
	}
	if opts.shutdown_timeout != 0 {
		a.opts.shutdown_timeout = opts.shutdown_timeout
	}
	if opts.base_url != '' {
		a.opts.base_url = trim_trailing_slashes(opts.base_url)
	}
	if opts.body_buffer_max != 0 {
		a.opts.body_buffer_max = opts.body_buffer_max
	}
	a.opts.limits = a.opts.limits.merged(opts.limits)
	a.limits = a.opts.limits.resolved()
	threshold := if opts.multipart.memory_threshold != 0 {
		opts.multipart.memory_threshold
	} else {
		a.opts.multipart.memory_threshold
	}
	temp_dir := if opts.multipart.temp_dir != '' {
		opts.multipart.temp_dir
	} else {
		a.opts.multipart.temp_dir
	}
	a.opts.multipart = MultipartOpts{
		memory_threshold: threshold
		temp_dir:         temp_dir
	}
	a.multipart = a.opts.multipart.resolved()
	if proxy := opts.trusted_proxy {
		a.opts.trusted_proxy = proxy.clone()
		nets := parse_trusted(proxy) or {
			a.trusted_err = err.msg()
			[]TrustedNet{}
		}
		a.trusted = nets
		// parse_trusted answers one network per entry, so a shorter list is the
		// failure the or-block already recorded.
		if nets.len == proxy.len {
			a.trusted_err = ''
		}
	}
	return a
}

// error_handler sets the function that renders a failure and returns the app, so
// the bootstrap reads top to bottom. It replaces the built-in renderer for every
// error the dispatcher produces — a handler error, a limit violation, a 404, a 405,
// a timeout and a recovered panic — and a panic inside the hook itself is logged
// and falls back to the built-in renderer instead of escaping:
//
//	app.error_handler(fn (mut c vix.Ctx, err IError) {
//		c.resp.status(500)
//		c.resp.text(err.msg())
//	})
//
// The hook is the renderer, not a post-processor: it is called with a clean
// response — no body, no headers, and the error's status already set — so a hook
// that writes only a body still answers with the right code, and nothing the
// failed handler wrote survives. `c.render_error(err)` is the built-in renderer,
// for a hook that wants the standard negotiated body and adds to it; a header on
// every response, errors included, is `on_status`'s job.
//
// The context is mutable, so the hook reads the request the way a middleware does —
// `c.req.header(.accept)`, `c.req.param('id')` — and a header lookup copies only the
// value the hook asks for. A hook that wants the status an
// `HttpError` carries recovers it with `err is vix.HttpError`.
pub fn (mut a App) error_handler(f fn (mut c Ctx, err IError)) &App {
	a.check_open('App.error_handler')
	a.error_fn = f
	return a
}

// on_status adds a function that sees every response before it leaves the
// application and returns the app. It runs once per request — for a handler
// response, a rendered error, a 404, a 405 and a limit rejection — and its result
// is what the adapter writes, so it is the place for a header every response
// carries. Several hooks run in registration order; a panic inside one is logged,
// the response it was given is restored, and the hooks after it do not run:
//
//	app.on_status(metrics.observe)
//	app.on_status(fn (mut c vix.Ctx) {
//		c.resp.append_header_custom('X-Request-ID', c.req.header(.accept)) or {}
//	})
//
// Like `error_handler`, the context is mutable: a response header derived from the
// request is the reason the hook exists. A handler that took the connection away
// with `takeover` or `detach` built no response, so the hooks are skipped for it.
pub fn (mut a App) on_status(f fn (mut c Ctx)) &App {
	a.check_open('App.on_status')
	a.status_fns << f
	return a
}

// on_panic adds a function that is called when the core frame recovers a panic,
// with the message and the request it happened on. It runs before the 500 is
// rendered, so it can report the panic to an error tracker; it cannot replace the
// response, and a panic inside the hook is logged and ignored. A user recover
// middleware installed with `App.use` catches first, so a panic it handles does not
// reach this hook.
//
//	app.on_panic(fn (mut c vix.Ctx, msg string) {
//		sentry.capture(msg, path: c.req.path(), route: c.req.route())
//	})
pub fn (mut a App) on_panic(f fn (mut c Ctx, msg string)) &App {
	a.check_open('App.on_panic')
	a.panic_fn = f
	return a
}

// ScratchOpts configures App.scratch. `factory` builds one scratch
// value per worker store; it runs once per store, when that store first creates
// the key. Without it, a zero `&T{}` is created.
@[params]
pub struct ScratchOpts {
pub:
	factory ?fn () Resettable
}

// scratch registers a per-middleware scratch factory and returns the key the middleware
// captures to read its value through `ctx.scratch[T](key)`. `T` must
// implement `Resettable`, checked at compile time, and the factory returns it, so
// the concrete type travels with the value. The first access in each request
// calls `reset()` before the handler sees the value, so a middleware cannot forget to
// clear its scratch. The factory runs once per worker store, when that store first
// creates the key, so `reset()` is where a middleware keeps what should survive (a
// buffer's capacity, for example).
//
// The adapter's execution lane owns the store and enters it for one request at a
// time, so two concurrent requests never share a value and a handler needs no
// lock around it. Register every key before `run`; an application that never
// calls this pays a nil check.
//
//	key := app.scratch[Buf](factory: fn () Resettable { return &Buf{} })
//	// in a handler
//	buf := c.scratch[Buf](key)
//
// The value is request-scoped, not process-scoped: an application that needs a
// cache shared by every request keeps it in the struct passed to `vix.new`.
//
// The factory is optional: without it a zero `&T{}` is created. Pass `factory`
// to supply constructor arguments or to initialize reference fields, which the
// zero value leaves nil.
pub fn (mut a App) scratch[T](opts ScratchOpts) ScratchKey {
	$if T !is Resettable {
		$compile_error('scratch: T must implement Resettable')
	}
	a.check_open('App.scratch')
	factory := opts.factory or {
		fn () Resettable {
			return &T{}
		}
	}
	idx := a.scratch_factories.len
	a.scratch_factories << factory
	return ScratchKey{
		idx: idx
	}
}

// run serves the application with one or more adapters and returns when they
// stop. The settings are resolved from the environment here, after the values
// written in code, and handed to the adapters; an adapter owns its transport, so
// its own configuration is the constructor's job:
//
//	app.run(http1.new(listen: [socket_server.tcp('', 8080)]),
//		http1.new(listen: [socket_server.tcp('', 8443)],
//			tls: socket_server.TlsConfig{cert: cert, key: key}))!
//
// All adapters share one signal watcher, one resolved Options and one shutdown
// deadline. `run` handles `SIGTERM` and `SIGINT`: the signal raises a flag, a
// watcher goroutine calls `stop`, and every adapter is told to stop accepting
// while the in-flight requests finish. `run` then waits for that shutdown to
// finish, so a caller that returns from `main` on `run` does not end the process
// under it. A shutdown that outlives `shutdown_timeout` is logged, not fatal — the
// adapters have already been told to stop. If `hub` created an event loop, `run`
// starts it before the adapters accept and `stop` closes it after they stop.
//
// A call with no adapters is an error. Every adapter is prepared before the
// shared hub thread starts, and an adapter that fails to run makes the others
// shut down before the first error is returned.
pub fn (mut a App) run(servers ...Server) ! {
	require_no_prealloc()
	if servers.len == 0 {
		return vix_error('App.run requires at least one server')
	}
	if a.trusted_err != '' {
		return error(a.trusted_err)
	}
	a.opts = a.opts.from_env()!
	a.opts.base_url = trim_trailing_slashes(a.opts.base_url)
	a.opts.limits = a.limits
	a.opts.multipart = a.multipart
	a.opts.shutdown_timeout = a.opts.shutdown_limit()
	a.opts.body_buffer_max = a.opts.body_buffer_limit()
	a.opts.workers = if a.opts.workers == 0 { cpu.available_cpus() } else { a.opts.workers }
	if a.opts.workers > max_workers {
		return vix_error('Options.workers must not exceed ${max_workers}, got ${a.opts.workers}')
	}
	a.env = a.opts.env or { Env.dev }
	if !isnil(a.hub_loop) && a.hub_auto && !isnil(a.hub_resize) {
		a.hub_resize(a.hub_loop, a.opts.workers) or { return err }
		a.hub_auto = false
	}
	// A `stop` that ran before `run` leaves nothing to serve. Returning here also
	// prevents a later adapter from starting after the shutdown already finished.
	if stdatomic.load_u64(&a.stopping) != 0 {
		return
	}
	a.validate_services()!
	a.servers = servers.clone()
	stdatomic.store_u64(&a.signaled, 0)
	a.install_signals()!
	stdatomic.store_u64(&a.serving, 1)
	defer {
		stdatomic.store_u64(&a.serving, 0)
		a.restore_signals()
		// A shutdown that already started has had its wait; a second one here would
		// give a stuck request another full timeout. It is still waited for: `run`
		// returning ends the process, and a shutdown cut off there is a connection
		// the caller was promised would be closed.
		if stdatomic.load_u64(&a.stopping) == 0 {
			a.shutdown_mu.lock()
			if stdatomic.load_u64(&a.stopping) == 0 {
				deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
				a.settle(deadline) or { eprintln('${err_prefix}shutdown: ${err.msg()}') }
				stdatomic.store_u64(&a.stopped, 1)
			}
			a.shutdown_mu.unlock()
		}
		if stdatomic.load_u64(&a.stopping) != 0 {
			a.await_stopped()
		}
	}
	// A stop that raced with the transition above saw `serving == 0` and did not
	// call the adapter; do not start it now that the shutdown is in progress.
	if stdatomic.load_u64(&a.stopping) != 0 {
		return
	}
	// The interface methods are mutable, and a mutable method cannot be called on
	// an immutable binding.
	for i in 0 .. a.servers.len {
		mut adapter := a.servers[i]
		if adapter is HubPreparer {
			mut prepared := adapter as HubPreparer
			prepared.prepare(a, a.opts) or {
				deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
				a.shutdown_servers(a.servers[..i], deadline) or {}
				return err
			}
		}
	}
	if stdatomic.load_u64(&a.stopping) != 0 {
		deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
		a.shutdown_servers(a.servers, deadline) or {}
		return
	}
	app := &a
	spawn watch_signals(app)
	if !isnil(a.hub_loop) {
		stdatomic.store_u64(&a.hub_running, 1)
		handle := a.hub_loop
		run := a.hub_run
		spawn fn [handle, run, app] () {
			run(handle) or { eprintln('${err_prefix}hub: ${err.msg()}') }
			stdatomic.store_u64(&app.hub_running, 0)
		}()
	}
	// Start the background services before any adapter accepts, so a handler
	// never sees a service that is not running yet. A failure leaves the defer
	// above to stop the services that already started and the hub.
	for i in 0 .. a.service_list.len {
		a.service_mu.lock()
		if a.shutting_down() {
			a.service_mu.unlock()
			return
		}
		mut service := a.service_list[i]
		name := service.name()
		call_service_start(mut service) or {
			a.service_mu.unlock()
			return error("service '${name}' start: ${err.msg()}")
		}
		a.started_services = i + 1
		a.service_mu.unlock()
	}
	done := chan string{cap: a.servers.len}
	for i in 0 .. a.servers.len {
		srv := a.servers[i]
		spawn run_server(app, srv, a.opts, done)
	}
	mut first := ''
	for _ in 0 .. a.servers.len {
		message := <-done
		if message != '' && first == '' {
			first = message
			deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
			a.shutdown_servers(a.servers, deadline) or {}
		}
	}
	if first != '' {
		return error(first)
	}
}

// run_server runs one adapter on its own goroutine and reports the failure
// message on done, empty on a clean stop.
fn run_server(app &App, server Server, opts Options, done chan string) {
	mut adapter := server
	mut message := ''
	adapter.run(app, opts) or { message = err.msg() }
	done <- message
}

// shutdown_server stops one adapter and reports the first failure message on
// done, empty on success. It lets every listener share one deadline in parallel.
fn shutdown_server(server Server, timeout time.Duration, done chan string) {
	mut adapter := server
	mut message := ''
	adapter.shutdown(timeout) or { message = err.msg() }
	done <- message
}

// shutdown_servers stops every server in parallel against one deadline. A stuck
// listener consumes only its own goroutine, not the time the others need to drain.
fn (a &App) shutdown_servers(servers []Server, deadline u64) ! {
	if servers.len == 0 {
		return
	}
	done := chan string{cap: servers.len}
	for srv in servers {
		spawn shutdown_server(srv, a.remaining(deadline), done)
	}
	mut failure := ?IError(none)
	for _ in 0 .. servers.len {
		message := <-done
		if message != '' && failure == none {
			failure = vix_error(message)
		}
	}
	if err := failure {
		return err
	}
}

// request_stop starts the graceful shutdown on a goroutine of its own and returns
// immediately. It is the call a handler uses: the transport shutdown waits for
// the handler that called it to return, so a handler calling `stop` would wait for
// itself until the shutdown deadline. The shutdown failures are logged the same
// way the signal watcher logs them.
pub fn (mut a App) request_stop() {
	app := &a
	spawn fn [app] () {
		app.stop() or { eprintln('${err_prefix}shutdown: ${err.msg()}') }
	}()
}

// stop starts a graceful shutdown and waits for the requests already running. New
// requests are refused with a 503 from the moment it starts, the adapter is told
// to stop accepting and to wait for every request handler it owns, and `run`
// returns once the whole shutdown has finished. A connection a handler detached is
// closed too, so a handler blocked in a read returns, and a connection attached to
// the hub is closed by the loop's close handshake, bounded by the hub's
// `close_timeout`; the whole wait is bounded by `shutdown_timeout`, and a second
// call only waits. A call before `run` has no adapter to stop and returns after
// the detached handlers and the worker pool finish; services whose `start` never
// ran are not stopped.
//
// `serve`/`serve_into` called directly in process are owned by the caller and are
// not tracked by `stop`; a transport adapter drains its own requests.
//
// It is safe to call from any goroutine outside the request it is draining, and
// it is what a signal watcher uses. A handler starts a shutdown with
// `request_stop`, which does not wait for the request that called it.
pub fn (mut a App) stop() ! {
	if !stdatomic.compare_and_swap_u64(&a.stopping, 0, 1) {
		a.await_stopped()
		a.shutdown_mu.lock()
		message := a.shutdown_err
		a.shutdown_mu.unlock()
		if message != '' {
			return error(message)
		}
		return
	}
	mut failure := ?IError(none)
	deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
	a.shutdown_mu.lock()
	a.shutdown_err = ''
	if stdatomic.load_u64(&a.stopped) == 0 {
		if stdatomic.load_u64(&a.serving) != 0 {
			a.shutdown_servers(a.servers, deadline) or {
				if failure == none {
					failure = err
				}
			}
		}
		a.settle(deadline) or {
			if failure == none {
				failure = err
			}
		}
		if err := failure {
			a.shutdown_err = err.msg()
		}
		stdatomic.store_u64(&a.stopped, 1)
	}
	a.shutdown_mu.unlock()
	if err := failure {
		return err
	}
}

// remaining returns the time left before deadline, or zero once it passed. It is
// the timeout handed to a shutdown step so every step shares one deadline.
fn (a &App) remaining(deadline u64) time.Duration {
	now := time.sys_mono_now()
	if now >= deadline {
		return time.Duration(0)
	}
	return time.Duration(deadline - now)
}

// await_stopped waits for the shutdown another goroutine started, so `run` does
// not return — and the process does not exit — while that shutdown is still
// closing connections. The wait is bounded by `shutdown_timeout`, the promise
// `stop` makes, and a shutdown still running at the deadline is reported rather
// than waited for, for the same reason a request that outlives it is.
fn (a &App) await_stopped() {
	deadline := time.sys_mono_now() + u64(a.opts.shutdown_limit())
	for stdatomic.load_u64(&a.stopped) == 0 {
		if time.sys_mono_now() >= deadline {
			eprintln('${err_prefix}shutdown: still running when the adapter returned')
			return
		}
		time.sleep(drain_poll_interval)
	}
}

// settle finishes the work a shutdown leaves behind inside the same deadline:
// it closes every detached connection first, so a handler blocked in a read
// returns, then stops the hub, waits for the detached handlers, stops the
// background services and closes the worker pool. The transport has already
// drained its own requests before settle runs. A handler that outlives the
// deadline is reported, not waited for; a service's `stop` must return when its
// timeout expires and reports its own failure.
fn (mut a App) settle(deadline u64) ! {
	mut failure := ?IError(none)
	a.close_detached()
	a.stop_hub(deadline)
	a.await_detached(deadline) or {
		if failure == none {
			failure = err
		}
	}
	a.stop_services(deadline) or {
		if failure == none {
			failure = err
		}
	}
	a.stop_pool(deadline)
	if err := failure {
		return err
	}
}

// stop_services stops the started services in reverse registration order inside
// the shared deadline, so a service registered after another can rely on the
// earlier one still running while it stops. Every service is stopped even when
// one fails or panics, a service that outlives the deadline is reported and not
// waited for, and every failure is collected with the service's name.
fn (mut a App) stop_services(deadline u64) ! {
	a.service_mu.lock()
	defer {
		a.service_mu.unlock()
	}
	mut failures := []string{}
	for a.started_services > 0 {
		a.started_services--
		mut service := a.service_list[a.started_services]
		name := service.name()
		timeout := a.remaining(deadline)
		done := chan ServiceStopResult{cap: 1}
		spawn run_service_stop(service, timeout, done)
		finished, result := await_service_stop(done, deadline)
		if !finished {
			failures << "service '${name}' stop: timed out after ${timeout}"
			continue
		}
		if result.failed {
			failures << "service '${name}' stop: ${result.msg}"
		}
	}
	if failures.len > 0 {
		return error(failures.join('; '))
	}
}

// stop_pool closes the worker pool: it refuses new jobs, lets the queued ones run and
// waits for the workers inside the shutdown deadline. A job that outlives it is
// reported by the pool and not waited for, for the same reason a request that does:
// the process is about to exit.
fn (mut a App) stop_pool(deadline u64) {
	if isnil(a.worker_pool) {
		return
	}
	mut workers := a.worker_pool
	a.worker_pool = unsafe { nil }
	workers.close_until(deadline)
}

// stop_hub asks the loop to close its connections with the close handshake and
// waits for the loop thread, bounded by the shutdown deadline. A loop that was
// never started is one branch; a loop that outlives the deadline is reported, not
// waited for, because the process is about to exit either way.
fn (mut a App) stop_hub(deadline u64) {
	if isnil(a.hub_loop) {
		return
	}
	stop := a.hub_stop
	stop(a.hub_loop)
	if stdatomic.load_u64(&a.hub_running) == 0 {
		// The loop never ran, so nothing will drain the close: release it here.
		release := a.hub_close
		release(a.hub_loop)
		return
	}
	for stdatomic.load_u64(&a.hub_running) != 0 {
		if time.sys_mono_now() >= deadline {
			eprintln('${err_prefix}shutdown: hub loop still running at the deadline')
			return
		}
		time.sleep(drain_poll_interval)
	}
}

// shutting_down reports whether a shutdown has started. A handler that hands a
// long-lived connection to `rt.serve` reads it to answer new work instead of
// taking a connection the shutdown will not wait for.
pub fn (a &App) shutting_down() bool {
	return stdatomic.load_u64(&a.stopping) != 0
}

// install_signals registers the termination handlers and the pipe that wakes the
// watcher. A signal context allows only an atomic flag and a `write` to an open
// descriptor, so the handler raises the flag and writes one byte — the swap makes
// it at most one byte per `run`, so a flood of signals cannot fill the pipe — and
// the watcher turns that byte into a `stop`. The closure is kept in `on_signal`,
// so it stays alive for as long as the adapter is running.
fn (mut a App) install_signals() ! {
	a.signal_pipe = os.pipe()!
	app := &a
	handler := fn [app] (_ os.Signal) {
		if stdatomic.compare_and_swap_u64(&app.signaled, 0, 1) {
			os.fd_write(app.signal_pipe.write_fd, 's')
		}
	}
	prev_term := os.signal_opt(.term, handler) or {
		os.fd_close(a.signal_pipe.read_fd)
		os.fd_close(a.signal_pipe.write_fd)
		a.signal_pipe.read_fd = -1
		a.signal_pipe.write_fd = -1
		return err
	}
	prev_int := os.signal_opt(.int, handler) or {
		os.signal_opt(.term, prev_term) or {}
		os.fd_close(a.signal_pipe.read_fd)
		os.fd_close(a.signal_pipe.write_fd)
		a.signal_pipe.read_fd = -1
		a.signal_pipe.write_fd = -1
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
// `run` — or the process after `run` returns — keeps the default disposition, and
// closes the write end of the pipe: a watcher still blocked on the read end gets
// EOF and returns, so an application that stops on its own leaves no goroutine
// behind.
fn (mut a App) restore_signals() {
	os.signal_opt(.term, a.prev_term) or {}
	os.signal_opt(.int, a.prev_int) or {}
	os.fd_close(a.signal_pipe.write_fd)
	a.signal_pipe.write_fd = -1
}

// watch_signals turns a termination signal into a shutdown. It blocks on the pipe
// the handler writes to, so a shutdown starts at once and an idle process wakes no
// timer. The read end belongs to this goroutine: it is closed here, on the signal
// path and on the EOF `restore_signals` produces.
fn watch_signals(app &App) {
	for {
		_, n := os.fd_read(app.signal_pipe.read_fd, 1)
		if n <= 0 {
			break
		}
		if stdatomic.load_u64(&app.signaled) != 0 {
			app.stop() or { eprintln('${err_prefix}shutdown: ${err.msg()}') }
			break
		}
	}
	os.fd_close(app.signal_pipe.read_fd)
}

// serve is the entry point of every adapter: it resolves the method, matches the
// path, runs the chain registered for that route and renders whatever the chain
// returns. The caller owns the `RawRequest`, so it must stay alive and unmodified
// until the response is built; a request the router cannot match is rendered as
// a 404 or a 405, never as an error the adapter has to handle.
//
// The in-process test client and the transport adapters both go through here, so
// a test exercises the same dispatch a socket does. A direct in-process call is
// synchronous and owned by the caller; `App.stop` drains transport adapters and
// detached work, not direct calls.
pub fn (a &App) serve(raw &RawRequest) Reply {
	mut c := Ctx{}
	a.serve_into(mut c, raw)
	return c.resp.snapshot()
}

// core_setup is the per-request setup a middleware may depend on: the deadline and
// the scratch store. It runs after the recover frame and before any user
// middleware, so a global middleware can read `remaining()` and `scratch[T]()`.
//
// The store is left in a `defer`, so a short-circuit or an unwind still returns
// it to its lane.
fn (a &App) core_setup() Layer {
	return fn [a] (next Handler) Handler {
		return fn [a, next] (mut c Ctx) ! {
			limits := a.limits
			raw := c.req.raw
			// The deadline is the only per-request cost of the limits, and it is off
			// unless the application set one: with no `request_timeout` nothing reads
			// the clock. The start is the transport's reading when it supplied one, so a
			// transport that already read the clock per event does not make the core read
			// it again.
			if limits.request_timeout > 0 {
				start := if c.req.raw.now != 0 { c.req.raw.now } else { time.sys_mono_now() }
				c.req.deadline = start + u64(limits.request_timeout)
			}
			mut store := unsafe { &ScratchStore(nil) }
			if a.scratch_factories.len > 0 {
				store = raw.scratch
				if isnil(store) || !store.enter(a.scratch_factories.len) {
					store = &ScratchStore{}
					store.enter(a.scratch_factories.len)
				}
				c.req.scratch_ptr = store
			}
			defer {
				if !isnil(store) {
					c.req.scratch_ptr = unsafe { nil }
					store.leave()
				}
			}
			next(mut c)!
		}
	}
}

// serve_into is `serve` for a caller that owns the context: it resets `c`, points
// it at `raw`, resolves the method, runs the global chain and marks the context
// expired once the response is built, so a retained `&Ctx` cannot read request data
// that the adapter has already reused.
//
// The global chain wraps the terminal that enforces the limits and dispatches, so a
// middleware installed with `App.use` sees every request: a 404, a 405, the
// automatic `OPTIONS`, a limit rejection and a shutdown 503 included. The deadline
// and the scratch store are set up before the user middleware, so a middleware can
// read `remaining()` and `scratch[T]()`. The route chain still runs only on a match,
// and `on_status` runs after everything else.
//
// A request whose method the router does not know still enters the chain: the
// method becomes `Method.unknown` and the dispatcher answers 405, so a middleware
// sees the request and can add to the response.
//
pub fn (a &App) serve_into(mut c Ctx, raw &RawRequest) {
	require_no_prealloc()
	c.reset()
	c.req.app_ptr = a
	c.req.raw = raw
	// The body source belongs to one request, so a reused RawRequest must not
	// carry the "already read" mark, the drain mark or the byte count into the
	// next one.
	c.req.raw.body_taken = false
	c.req.raw.body_complete = false
	c.req.raw.body_read = 0
	// The recover frame is here rather than in the chain so that it wraps the whole
	// request with one defer and no middleware layer, while a user recover installed
	// through `App.use` still catches first: it runs inside the chain, this is the
	// last resort. `finish` is registered first, so a caught panic renders its
	// response before the status hooks run and the context is marked expired.
	defer {
		a.finish(mut c)
	}
	defer {
		if msg := recover() {
			a.panic_response(mut c, msg)
		}
	}
	// A detached request allocates on the ordinary heap from `detach` on, and the
	// transport frees the arena after this returns, so the scope is closed on the
	// panic path here, before the answer is rendered into that arena. `finish`
	// closes it on every other path; neither pays for a defer of its own.
	c.req.method = request_method(raw.method)
	a.chain(mut c) or { a.fail_response(mut c, err) }
}

// finish runs the response hook and sets the expiry mark on the single path out of a
// request. `serve_into` defers it, so the mark is set even when a panic escapes the
// core frame; the hook has its own recover frame, so a panicking hook cannot skip
// the mark. A handler that took the connection away produced no response, so the
// hook is skipped: there is nothing on the wire for it to rewrite.
fn (a &App) finish(mut c Ctx) {
	if a.status_fns.len > 0 && c.resp.takeover == .none {
		a.status_guarded(mut c)
	}
	// A spilled form owns temp files until the request ends, so they are removed
	// on the single path out, a panic included.
	c.req.cleanup_temp()
	c.req.expired = true
}

// serve_terminal is the end of the global chain: it refuses a request during a
// shutdown, enforces the limits and dispatches. The deadline and the scratch store
// are already set up by `core_setup`, before the user middleware.
fn (a &App) serve_terminal(mut c Ctx) ! {
	if stdatomic.load_u64(&a.stopping) != 0 {
		return fail(
			status:  503
			code:    'shutting_down'
			message: 'server is shutting down'
		)
	}
	limits := a.limits
	raw := c.req.raw
	count := if raw.header_count > 0 {
		raw.header_count
	} else if headers_cannot_exceed(raw.headers.len, limits.max_header_count) {
		0
	} else {
		header_count_upto(raw.headers, limits.max_header_count)
	}
	if err := limits.headers_error(count, raw.headers.len) {
		return err
	}
	if err := limits.body_error(raw.body_length()) {
		return err
	}
	a.dispatch_into(mut c) or {
		if c.req.timed_out() {
			return a.limits.timeout_error()
		}
		return err
	}
	if c.req.timed_out() {
		return a.limits.timeout_error()
	}
}

// status_guarded applies the `on_status` hooks under one recover frame: a hook
// that panics is logged and the response it was given is restored, because a
// post-processing failure must not turn a 200 into an empty one. The caller checks
// that at least one hook exists, so the snapshot is taken only when it is needed.
fn (a &App) status_guarded(mut c Ctx) {
	status := c.resp.status
	body := c.resp.body
	body_buf := if body is Bytes { c.resp.body_buf.clone() } else { []u8{} }
	ct := c.resp.content_type
	ct_set := c.resp.content_type_set
	headers := c.resp.headers.clone()
	committed := c.resp.committed
	defer {
		if msg := recover() {
			eprintln('${err_prefix}on_status panicked: ${msg}')
			c.resp.status = status
			c.resp.body = body
			if body is Bytes {
				c.resp.body_buf = body_buf
			}
			c.resp.content_type = ct
			c.resp.content_type_set = ct_set
			c.resp.headers = headers
			c.resp.committed = committed
		}
	}
	for hook in a.status_fns {
		hook(mut c)
	}
}

// fail_response renders a failure into the context: the `error_handler` hook when
// one is set and the built-in renderer otherwise. An error response replaces
// whatever the chain wrote, so a header the handler set before it failed does not
// leak into the error; a header a middleware committed before `next` is not the
// handler's and stays.
fn (a &App) fail_response(mut c Ctx, err IError) {
	if isnil(a.error_fn) {
		c.render_error(err)
		return
	}
	// The hook is the renderer, so it starts from a clean response and only the
	// status is carried over: a hook that writes a body and nothing else still
	// answers with the code the error asked for.
	c.resp.headers.trim(c.resp.committed)
	c.resp.content_type_set = false
	c.resp.body = Text{}
	c.resp.body_buf.clear()
	c.resp.content_type = ''
	c.resp.status = if err is HttpError { err.status } else { 500 }
	a.error_guarded(mut c, err)
}

// error_guarded calls the `error_handler` hook inside a recover frame. The
// response the hook was given is clean, so a panicking hook leaves nothing worth
// keeping: the fallback renders the error from scratch, which also drops a header
// the hook had already appended before it failed.
fn (a &App) error_guarded(mut c Ctx, err IError) {
	defer {
		if msg := recover() {
			eprintln('${err_prefix}error_handler panicked: ${msg}')
			c.render_error(err)
		}
	}
	a.error_fn(mut c, err)
}

// panic_response turns a recovered panic into a 500. V's `recover()` returns only
// the message, so the log line carries the request identity instead of a stack
// trace: the method and the route pattern say where the panic happened.
//
// The renderer runs under its own recover frame: a panic inside the error path must
// not escape to an adapter that recovers nothing, so the fallback is a minimal 500
// that touches no user code.
fn (a &App) panic_response(mut c Ctx, msg string) {
	defer {
		if _ := recover() {
			c.resp.headers.trim(c.resp.committed)
			c.resp.status = 500
			c.resp.body = Text{}
			c.resp.body_buf.clear()
			c.resp.content_type = content_type_text
			c.resp.content_type_set = false
		}
	}
	eprintln('${err_prefix}panic on ${c.req.method().str()} ${c.req.route()}: ${msg}')
	a.panic_guarded(mut c, msg)
	a.fail_response(mut c, fail(
		status:  500
		code:    'internal'
		message: msg
	))
}

// panic_guarded runs the `on_panic` hook: a hook that panics must not replace the
// 500 the core frame is about to render, so it is logged and ignored.
fn (a &App) panic_guarded(mut c Ctx, msg string) {
	if isnil(a.panic_fn) {
		return
	}
	defer {
		if m := recover() {
			eprintln('${err_prefix}on_panic panicked: ${m}')
		}
	}
	a.panic_fn(mut c, msg)
}

// allow_methods adds the implicit HEAD to the methods a path accepts when
// HEAD-to-GET is enabled and the path has a GET handler, keeping enum order:
// HEAD sits before OPTIONS. A disabled fallback or an explicit HEAD route leaves
// the list unchanged.
fn (a &App) allow_methods(allowed []string) []string {
	if !a.head_to_get || !allowed.contains('GET') || allowed.contains('HEAD') {
		return allowed
	}
	mut out := []string{cap: allowed.len + 1}
	mut added := false
	for name in allowed {
		if name == 'OPTIONS' && !added {
			out << 'HEAD'
			added = true
		}
		out << name
	}
	if !added {
		out << 'HEAD'
	}
	return out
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

// dispatch_into is the match-and-render half of a request. The global chain has
// already run, the limits are already applied and the method is already resolved, so
// this function only matches the path and runs the chain of the route that matched.
fn (a &App) dispatch_into(mut c Ctx) ! {
	method := c.req.method
	if method == .unknown {
		mut allowed := []string{}
		for known in methods {
			if a.router.trie.match(known, c.req.raw.path).kind == .hit {
				allowed << known.str()
			}
		}
		if allowed.len == 0 {
			return fail(
				status:  404
				code:    'not_found'
				message: 'no route for ${c.req.raw.path.bytestr()}'
			)
		}
		return fail(
			status:  405
			code:    'method_not_allowed'
			message: 'unsupported method `${c.req.raw.method.bytestr()}`'
			allow:   allow_value(a.allow_methods(allowed))
		)
	}
	c.req.params.clear()
	mut result := a.router.trie.match(method, c.req.raw.path)
	if method == .head && a.head_to_get && result.kind != .hit {
		fallback := a.router.trie.match(.get, c.req.raw.path)
		if fallback.kind == .hit {
			result = fallback
		}
	}
	match result.kind {
		.hit {
			entry := a.router.routes[result.handler]
			c.req.route = entry.path
			if entry.has_params {
				extract_params(entry.segments, c.req.raw.path, mut c.req.params)
			}
			entry.handler(mut c)!
			return
		}
		.method_not_allowed {
			allow := allow_value(a.allow_methods(result.allowed))
			// OPTIONS is answered for every path the router knows, so a client never
			// has to register a handler that only repeats `Allow`.
			if method == .options {
				c.resp.status = 204
				c.resp.append_header(.allow, allow)!
				return
			}
			// The renderer writes `Allow` from the error after it trims the block, so
			// the header survives without committing what a middleware wrote before
			// `next`.
			return fail(
				status:  405
				code:    'method_not_allowed'
				message: 'route does not accept ${method.str()}'
				allow:   allow
			)
		}
		.not_found {
			return fail(
				status:  404
				code:    'not_found'
				message: 'no route for ${c.req.raw.path.bytestr()}'
			)
		}
	}
}
