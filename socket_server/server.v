module socket_server

import hub
import sync
import sync.stdatomic
import time
import vix
import vix.internal.addr as vaddr
import vix.internal.cpu

const err_prefix = 'vix/socket_server: '

// The transport's defaults. A zero field of `Options` means "use the default",
// except `max_conns`, where zero means unlimited, so a caller configures only what
// it cares about.
const default_read_buffer = 4 * 1024
const default_write_buffer = 16 * 1024
const default_idle_timeout = 60 * time.second
const default_header_timeout = 10 * time.second
const accept_backoff_min = 1 * time.millisecond
// listen_backlog is the pending-connection queue the listener asks for. The net
// default of 128 overflows during a connection ramp; the kernel caps it at its
// own somaxconn.
const listen_backlog = 4096
const accept_backoff_max = 100 * time.millisecond

// Options is the transport's configuration. It carries only what the transport
// decides: the listener address, the buffers it owns, how many connections it
// serves at once, how long it waits and the TLS certificate pair. The deployment
// settings — the workers, the limits and the shutdown timeout — belong to the
// application and reach the transport through `App.run`, so there is one source
// for each value.
@[params]
pub struct Options {
pub mut:
	// read_buffer is the read buffer each connection is accepted with, in bytes.
	// It is the one buffer a connection pays for before it has sent anything, so
	// it is also the floor of the transport's per-connection memory: the 4 KiB
	// default is what `fasthttp` and Go's `net/http` reserve, and a request that
	// does not fit grows the buffer instead of being refused.
	read_buffer int
	// write_buffer is how much unsent response a connection may hold before the
	// worker stops serving it, as a multiple of this value: a peer that pipelines
	// without reading must not grow the output without bound. It is not the size
	// of the response buffer, which starts empty and grows with the answers the
	// connection actually receives.
	write_buffer int
	// max_conns is the maximum number of simultaneous connections; excess
	// connections get a 503 and are closed. Zero means unlimited and keeps no
	// connection counter on the accept path.
	max_conns      int
	idle_timeout   time.Duration
	header_timeout time.Duration
	// addr is the listener address, for example `:8080` or `127.0.0.1:8080`.
	// It is required; `App.listen` is for adapters that read the application's
	// address.
	addr string
	// tls_cert is the PEM certificate chain path. Empty disables TLS.
	tls_cert string
	// tls_key is the PEM private key path. Required when tls_cert is set.
	tls_key string
}

// resolved returns `o` with every unset field replaced by its default.
fn (o Options) resolved() Options {
	mut r := o
	if r.read_buffer <= 0 {
		r.read_buffer = default_read_buffer
	}
	if r.write_buffer <= 0 {
		r.write_buffer = default_write_buffer
	}
	if r.max_conns < 0 {
		r.max_conns = 0
	}
	if r.idle_timeout <= 0 {
		r.idle_timeout = default_idle_timeout
	}
	if r.header_timeout <= 0 {
		r.header_timeout = default_header_timeout
	}
	return r
}

// validate_opts checks the listener address and the TLS pair before a listener
// is bound.
fn validate_opts(opts Options) ! {
	if opts.addr == '' {
		return error('${err_prefix}Options.addr is required; pass it to http1.new')
	}
	if (opts.tls_cert == '') != (opts.tls_key == '') {
		if opts.tls_cert == '' {
			return error('${err_prefix}Options.tls_key requires Options.tls_cert')
		}
		return error('${err_prefix}Options.tls_cert requires Options.tls_key')
	}
}

// new returns the socket transport for `App.run`, configured with `opts` and
// the protocol factory that drives each connection.
pub fn new(opts Options, factory ProtocolFactory) vix.Server {
	return new_server(opts, factory)
}

// new_server returns the concrete socket transport server. Protocol adapters
// such as `vix.http1` use it to delegate `run`, `shutdown`, `bound_addr` and
// `live`.
pub fn new_server(opts Options, factory ProtocolFactory) &Server {
	return &Server{
		opts:    opts.resolved()
		factory: factory
	}
}

// server is the transport `App.run` drives. It is internal: the public entry
// point is `new`, because the transport's settings are the transport's own and not the
// adapter contract's. On Linux the loops accept from the listeners they watch and
// `run` waits for shutdown; on a platform without balanced SO_REUSEPORT `run`
// keeps the dedicated accept loop. `shutdown` closes the listeners.
// Server is the socket transport driven by `App.run`. It owns listeners, worker
// loops, TLS sessions, buffers and connection lifecycle; the protocol factory
// owns HTTP framing and request handling.
@[heap]
pub struct Server {
mut:
	mu              sync.Mutex
	app             &vix.App = unsafe { nil }
	opts            Options
	factory         ProtocolFactory
	limits          vix.Limits
	body_buffer_max int
	// bound is the address the listeners bound to, reported by bound_addr once
	// prepare has bound them and empty before that.
	bound    string
	stopping u64
	// listener_fd is the fallback accept loop's blocking listener on a platform
	// whose SO_REUSEPORT does not balance connections. On Linux it stays -1 and
	// every worker owns its own listener.
	listener_fd int = -1
	// workers are the event loops, each on its own thread, and each owning the
	// connections it accepted. A connection is handed to one of them and never
	// moves, so its state is touched by one thread.
	workers []&Worker
	// conns is how many connections the workers are serving when max_conns is
	// set; an unlimited transport keeps no counter.
	conns         u64
	prepared      bool
	running       bool
	loops_started bool
	drain_started bool
	quiesced      bool
	// stop_cond wakes run when shutdown sets stopping. It is created under mu
	// before the loops start, so a shutdown can always broadcast to it.
	stop_cond &sync.Cond = unsafe { nil }
}

// bound_addr returns the address the transport listens on, which a test needs
// when it asked for a port the operating system chose.
pub fn (mut s Server) bound_addr() string {
	s.mu.lock()
	bound := s.bound
	s.mu.unlock()
	return bound
}

// live returns how many connections the transport is still serving when it has a
// connection limit. An unlimited transport keeps no counter and reports zero.
pub fn (s &Server) live() int {
	return int(stdatomic.load_u64(&s.conns))
}

// reserve_conn takes a connection slot when the transport has a limit. It reports
// whether the connection may be served. Accepts run on every worker loop, so the
// add-first atomic is the admission point shared by all of them; it rolls the
// slot back when the limit is already reached. An unlimited transport reserves
// nothing.
fn (mut s Server) reserve_conn() bool {
	if s.opts.max_conns <= 0 {
		return true
	}
	if stdatomic.add_u64(&s.conns, 1) > u64(s.opts.max_conns) {
		stdatomic.sub_u64(&s.conns, 1)
		return false
	}
	return true
}

// release_conn returns the slot a limited transport reserved for a connection.
fn (mut s Server) release_conn() {
	if s.opts.max_conns > 0 {
		stdatomic.sub_u64(&s.conns, 1)
	}
}

// prepare binds the listeners and creates the workers without starting the loops.
// On Linux every worker binds its own SO_REUSEPORT listener, so each loop accepts
// on its own socket and the kernel spreads connections across loops without a
// cross-thread queue. On a platform without balanced SO_REUSEPORT one listener is
// bound for the fallback accept loop. `App.run` calls it before it starts the hub
// thread, so every shared loop gets its transport while it is still idle; `run`
// also calls it for direct users.
pub fn (mut s Server) prepare(app &vix.App, opts vix.Options) ! {
	s.mu.lock()
	if s.prepared {
		s.mu.unlock()
		return
	}
	if stdatomic.load_u64(&s.stopping) != 0 {
		s.mu.unlock()
		return
	}
	validate_opts(s.opts) or {
		s.mu.unlock()
		return err
	}
	addr := s.opts.addr
	s.app = app
	s.limits = opts.limits
	s.body_buffer_max = opts.body_buffer_max
	// One loop per worker, and the application's worker count decides how many.
	// When the application created a hub pool, its loops are these workers: HTTP
	// and WebSocket then share the same event loops and the same cores. A pool
	// created with the default worker count is resized to the configured count
	// before the application starts it.
	mut pool := unsafe { &hub.Pool(nil) }
	mut shared := false
	if p := app.hub_pool() {
		pool = p
		shared = true
	}
	count := if shared {
		pool.workers()
	} else if opts.workers == 0 {
		cpu.available_cpus()
	} else {
		opts.workers
	}
	mut start_failure := ?IError(none)
	for i in 0 .. count {
		mut loop := unsafe { &hub.Hub(nil) }
		if shared {
			if l := pool.loop_at(i) {
				loop = l
			}
		}
		w := new_worker_on(s, loop) or {
			start_failure = err
			break
		}
		s.workers << w
	}
	if err := start_failure {
		s.mu.unlock()
		s.close_prepared_workers()
		return err
	}
	// Bind after the TLS configurations loaded, so a bad certificate or key is
	// reported before a port is taken. On Linux every worker gets its own
	// SO_REUSEPORT listener, so the kernel spreads connections across loops with
	// no shared socket lock. A platform whose SO_REUSEPORT does not balance
	// connections (macOS) keeps the dedicated accept loop and hands accepted
	// sockets to the workers' queues; the loops do not watch the listener there.
	$if linux {
		reuse_port := count > 1
		mut bind_addr := addr
		for mut w in s.workers {
			fd, bound := listen_socket(bind_addr, reuse_port) or {
				s.mu.unlock()
				s.close_prepared_workers()
				return err
			}
			w.listener_fd = fd
			if s.bound == '' {
				s.bound = bound
				// Every worker must bind the same resolved address and port.
				if reuse_port {
					bind_addr = bound
				}
			}
		}
		// Register the listeners while the loops are still idle: a shared loop is
		// not running yet and an owned loop starts in run.
		for mut w in s.workers {
			w.loop.watch(hub.Watch{
				id:      w.listener_id
				fd:      w.listener_fd
				read:    true
				on_read: worker_on_listener
			}) or {
				s.mu.unlock()
				s.close_prepared_workers()
				return err
			}
			w.listener_registered = true
		}
	} $else {
		fd, bound := listen_socket(addr, false) or {
			s.mu.unlock()
			s.close_prepared_workers()
			return err
		}
		set_listener_blocking(fd) or {
			close_fd(fd)
			s.mu.unlock()
			s.close_prepared_workers()
			return err
		}
		s.listener_fd = fd
		if s.bound == '' {
			s.bound = bound
		}
	}
	s.prepared = true
	s.mu.unlock()
}

// close_prepared_workers releases loops and listeners created before `run`
// started them. Shared loops belong to the application's hub and are left
// untouched; their listener watches are removed before the sockets close.
fn (mut s Server) close_prepared_workers() {
	s.close_server_listener()
	for w in s.workers {
		if w.listener_fd >= 0 {
			w.close_listener(mut w.loop)
		}
		if w.owned_loop {
			w.loop.close()
		}
		w.free_tls()
	}
	s.workers.clear()
	s.bound = ''
}

// close_server_listener closes the fallback accept loop's listener, if one was
// bound. It takes the descriptor under the lock so shutdown and a failed prepare
// cannot close it twice.
fn (mut s Server) close_server_listener() {
	s.mu.lock()
	fd := s.listener_fd
	s.listener_fd = -1
	s.mu.unlock()
	if fd >= 0 {
		close_fd(fd)
	}
}

// run starts the transport loops and serves until shutdown.
pub fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	s.prepare(app, opts)!
	s.mu.lock()
	if stdatomic.load_u64(&s.stopping) != 0 {
		s.mu.unlock()
		return
	}
	if s.running {
		s.mu.unlock()
		return error('${err_prefix}server is already running')
	}
	if s.workers.len == 0 {
		s.mu.unlock()
		return error('${err_prefix}server is not prepared')
	}
	s.running = true
	s.loops_started = true
	if isnil(s.stop_cond) {
		s.stop_cond = sync.new_cond(&s.mu)
	}
	mut workers := []&Worker{cap: s.workers.len}
	for w in s.workers {
		workers << w
	}
	s.mu.unlock()
	for w in workers {
		if w.owned_loop {
			spawn w.run()
		}
	}
	defer {
		s.mu.lock()
		s.running = false
		s.mu.unlock()
	}
	$if linux {
		// The listeners are watched by the loops themselves, so run has no accept
		// loop to unblock: it waits for shutdown to announce that accepting stopped.
		s.mu.lock()
		for stdatomic.load_u64(&s.stopping) == 0 {
			s.stop_cond.wait()
		}
		s.mu.unlock()
	} $else {
		// The fallback accept loop runs on this thread and hands each connection
		// to a worker in turn. Shutdown closes the listener to unblock accept.
		listener_fd := s.listener_fd
		mut next := 0
		mut backoff := time.Duration(0)
		for {
			if stdatomic.load_u64(&s.stopping) != 0 {
				return
			}
			mut ip_buf := [64]u8{}
			mut ip_len := 0
			fd := accept_fd(listener_fd, &ip_buf[0], 64, &ip_len)
			if fd < 0 {
				if C.errno == C.EINTR {
					continue
				}
				if stdatomic.load_u64(&s.stopping) != 0 {
					return
				}
				backoff = next_accept_backoff(backoff)
				time.sleep(backoff)
				continue
			}
			backoff = 0
			if !s.reserve_conn() {
				s.factory.refuse(fd, s.opts)
				continue
			}
			w := workers[next % workers.len]
			next++
			w.enqueue_conn(fd, ip_buf, ip_len)
		}
	}
}

// stop_workers stops the loops a failed start already launched and waits for
// their threads to release the hub descriptors. It is called with `s.mu`
// released and leaves `s.workers` empty, so a later shutdown has nothing to post.
fn (mut s Server) stop_workers() {
	for w in s.workers {
		w.loop.stop()
	}
	for w in s.workers {
		if !w.owned_loop {
			continue
		}
		for stdatomic.load_u64(&w.stopped) == 0 {
			time.sleep(time.millisecond)
		}
	}
	for w in s.workers {
		w.free_tls()
	}
	s.workers.clear()
}

// shutdown stops accepting and joins every loop, which closes its connections
// and returns. On Linux a listener is closed on its loop thread by close_all, so
// a descriptor the loop may still be waiting on is never closed under it; the
// fallback accept loop's listener is closed here to unblock accept. A request
// that is being served when the shutdown arrives finishes first: the close runs
// on the loop's thread, and the loop only reaches it between events. Under a
// future M:N scheduler the same wait is the join of the request tasks owned by
// the loop, not a thread handshake.
//
// The wait is bounded by `timeout`; an expired deadline returns an error and
// leaves the workers and their request memory allocated, because a handler may
// still be running on them.
pub fn (mut s Server) shutdown(timeout time.Duration) ! {
	deadline := time.sys_mono_now() + u64(if timeout > 0 { timeout } else { 0 })
	s.mu.lock()
	stdatomic.store_u64(&s.stopping, 1)
	if s.quiesced {
		s.mu.unlock()
		return
	}
	mut workers := []&Worker{cap: s.workers.len}
	for w in s.workers {
		workers << w
	}
	if !s.loops_started {
		s.quiesced = true
		if !isnil(s.stop_cond) {
			s.stop_cond.broadcast()
		}
		s.mu.unlock()
		s.close_server_listener()
		for w in workers {
			if w.listener_fd >= 0 {
				w.close_listener(mut w.loop)
			}
			if w.owned_loop {
				w.loop.close()
			}
			w.free_tls()
		}
		return
	}
	post := !s.drain_started
	s.drain_started = true
	if !isnil(s.stop_cond) {
		s.stop_cond.broadcast()
	}
	s.mu.unlock()
	s.close_server_listener()
	if post {
		for w in workers {
			w.loop.post(fn [w] (mut h hub.Hub) {
				w.close_all(mut h)
			})
		}
	}
	for w in workers {
		for stdatomic.load_u64(&w.stopped) == 0 {
			if time.sys_mono_now() >= deadline {
				return error('${err_prefix}shutdown timed out waiting for request tasks')
			}
			time.sleep(time.millisecond)
		}
	}
	s.mu.lock()
	s.quiesced = true
	s.mu.unlock()
	for w in workers {
		w.free_tls()
	}
}

// next_accept_backoff doubles the delay after a failed accept, bounded so a
// persistent error does not spin a listener or delay shutdown for long.
fn next_accept_backoff(current time.Duration) time.Duration {
	if current <= 0 {
		return accept_backoff_min
	}
	next := current * 2
	if next > accept_backoff_max {
		return accept_backoff_max
	}
	return next
}

// split_addr splits a listen address into a host and a port. The port is always
// last, so the last colon separates it; a bracketed host is an IPv6 literal and
// its brackets are dropped.
fn split_addr(addr string) !(string, int) {
	host, port := vaddr.split_listen_addr(addr) or {
		return error('${err_prefix}${err.msg()}')
	}
	return host, port
}
