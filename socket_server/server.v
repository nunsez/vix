module socket_server

#include <errno.h>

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
// decides: the listener addresses, the buffers it owns, how many connections it
// serves at once, how long it waits and the TLS configuration. The deployment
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
	// listen is the list of listener addresses; at least one is required.
	listen []Address
	// tls enables TLS when cert is non-empty.
	tls TlsConfig
	// unlink_existing removes a stale Unix socket at the path before binding.
	unlink_existing bool
}

// TlsConfig configures TLS for one transport server. An empty cert disables TLS;
// cert and key are PEM file paths and must be set together. alpn is the server's
// ALPN preference list; empty uses the protocol default.
pub struct TlsConfig {
pub mut:
	cert string
	key  string
	alpn []string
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
	if r.tls.cert != '' && r.tls.alpn.len == 0 {
		r.tls.alpn = ['http/1.1']
	}
	return r
}

// validate_opts checks the listener addresses and the TLS pair before a listener
// is bound.
fn validate_opts(opts Options) ! {
	if opts.listen.len == 0 {
		return error('${err_prefix}Options.listen is required; pass at least one listener address')
	}
	for addr in opts.listen {
		match addr {
			Tcp {
				if addr.port < 0 || addr.port > 65535 {
					return error('${err_prefix}Options.listen has an invalid TCP port ${addr.port}')
				}
			}
			Unix {
				if addr.path == '' {
					return error('${err_prefix}Options.listen has an empty Unix socket path')
				}
			}
		}
	}
	if (opts.tls.cert == '') != (opts.tls.key == '') {
		if opts.tls.cert == '' {
			return error('${err_prefix}TlsConfig.key requires TlsConfig.cert')
		}
		return error('${err_prefix}TlsConfig.cert requires TlsConfig.key')
	}
	if opts.tls.cert == '' && opts.tls.alpn.len > 0 {
		return error('${err_prefix}TlsConfig.alpn requires TlsConfig.cert and TlsConfig.key')
	}
	for proto in opts.tls.alpn {
		if proto.len == 0 || proto.len > 255 {
			return error('${err_prefix}TlsConfig.alpn contains an invalid protocol name')
		}
	}
}

// new returns the socket transport for `App.run`, configured with `opts` and
// the protocol factory that drives each connection.
pub fn new(opts Options, factory ProtocolFactory) &Server {
	return new_server(opts, factory)
}

// new_server is the shared constructor behind new; protocol adapters use new to
// delegate `run`, `shutdown`, `bound_addr` and `live`.
fn new_server(opts Options, factory ProtocolFactory) &Server {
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
// SharedListener is one listener the server's shared accept loop polls. Unix
// listeners and TCP listeners on platforms without balanced SO_REUSEPORT live
// here; Linux TCP listeners belong to the workers instead.
struct SharedListener {
mut:
	addr      Address
	fd        int = -1
	bound     string
	unix_path string
}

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
	// shared_listeners are the listeners the shared accept loop polls: Unix
	// listeners on every platform and TCP listeners on a platform whose
	// SO_REUSEPORT does not balance connections.
	shared_listeners []SharedListener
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
	// reported before a port is taken. On Linux every TCP address gets one
	// SO_REUSEPORT listener per worker, so the kernel spreads connections across
	// loops with no shared socket lock. Unix listeners and TCP listeners on a
	// platform whose SO_REUSEPORT does not balance connections use the shared
	// accept loop and hand accepted sockets to the workers' queues.
	for addr in s.opts.listen {
		match addr {
			Tcp {
				$if linux {
					reuse_port := count > 1
					mut bind_addr := addr
					mut bound_addr := ''
					for wi in 0 .. s.workers.len {
						fd, bound := listen_socket(bind_addr, reuse_port) or {
							s.mu.unlock()
							s.close_prepared_workers()
							return err
						}
						if bound_addr == '' {
							bound_addr = bound
							if reuse_port {
								host, port := split_addr(bound) or {
									close_fd(fd)
									s.mu.unlock()
									s.close_prepared_workers()
									return err
								}
								bind_addr = Tcp{
									host: host
									port: port
								}
							}
						}
						mut w := s.workers[wi]
						idx := w.listeners.len
						w.listeners << WorkerListener{
							fd: fd
							id: w.base_id | vix_socket_server_listener_bit | u64(idx)
						}
					}
					if s.bound == '' {
						s.bound = bound_addr
					}
				} $else {
					fd, bound := listen_socket(addr, false) or {
						s.mu.unlock()
						s.close_prepared_workers()
						return err
					}
					s.shared_listeners << SharedListener{
						addr:  addr
						fd:    fd
						bound: bound
					}
					if s.bound == '' {
						s.bound = bound
					}
				}
			}
			Unix {
				fd := listen_unix(addr.path, s.opts.unlink_existing) or {
					s.mu.unlock()
					s.close_prepared_workers()
					return err
				}
				s.shared_listeners << SharedListener{
					addr:      addr
					fd:        fd
					bound:     addr.path
					unix_path: addr.path
				}
				if s.bound == '' {
					s.bound = addr.path
				}
			}
		}
	}
	// Register the worker listeners while the loops are still idle: a shared loop
	// is not running yet and an owned loop starts in run.
	$if linux {
		for mut w in s.workers {
			for mut l in w.listeners {
				w.loop.watch(hub.Watch{
					id:      l.id
					fd:      l.fd
					read:    true
					on_read: worker_on_listener
				}) or {
					s.mu.unlock()
					s.close_prepared_workers()
					return err
				}
				l.registered = true
			}
		}
	}
	s.prepared = true
	s.mu.unlock()
}

// close_prepared_workers releases loops and listeners created before `run`
// started them. Shared loops belong to the application's hub and are left
// untouched; their listener watches are removed before the sockets close.
fn (mut s Server) close_prepared_workers() {
	s.close_shared_listeners()
	for mut w in s.workers {
		w.close_listeners(mut w.loop)
		if w.owned_loop {
			w.loop.close()
		}
		w.free_tls()
	}
	s.workers.clear()
	s.bound = ''
}

// close_shared_listeners closes the shared accept loop's listeners and removes
// the Unix socket paths this server created. It is idempotent.
fn (mut s Server) close_shared_listeners() {
	s.mu.lock()
	for mut l in s.shared_listeners {
		if l.fd >= 0 {
			fd := l.fd
			l.fd = -1
			close_fd(fd)
		}
		if l.unix_path != '' {
			unlink_socket(l.unix_path)
			l.unix_path = ''
		}
	}
	s.mu.unlock()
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
	has_shared := s.shared_listeners.len > 0
	s.mu.unlock()
	for w in workers {
		if w.owned_loop {
			spawn w.run()
		}
	}
	if has_shared {
		spawn s.accept_shared(workers)
	}
	defer {
		s.mu.lock()
		s.running = false
		s.mu.unlock()
	}
	// The listeners are watched by the loops or the shared accept thread, so run
	// waits for shutdown to announce that accepting stopped.
	s.mu.lock()
	for stdatomic.load_u64(&s.stopping) == 0 {
		s.stop_cond.wait()
	}
	s.mu.unlock()
}

// accept_shared polls the shared listeners and hands accepted connections to the
// workers in turn. It runs on its own thread while the loops serve; a non-blocking
// accept never stalls a loop, and the poll timeout lets shutdown stop it without
// closing a descriptor underneath a syscall.
fn (mut s Server) accept_shared(workers []&Worker) {
	mut fds := []int{len: s.shared_listeners.len}
	mut ready := []int{len: s.shared_listeners.len}
	mut next := 0
	for {
		if stdatomic.load_u64(&s.stopping) != 0 {
			return
		}
		s.mu.lock()
		count := s.shared_listeners.len
		if count == 0 {
			s.mu.unlock()
			return
		}
		for i in 0 .. count {
			fds[i] = s.shared_listeners[i].fd
		}
		s.mu.unlock()
		rc := poll_listeners(fds[..count], 100, ready)
		if stdatomic.load_u64(&s.stopping) != 0 {
			return
		}
		if rc <= 0 {
			if rc < 0 {
				time.sleep(time.millisecond)
			}
			continue
		}
		for j in 0 .. rc {
			idx := ready[j]
			if idx < 0 || idx >= count {
				continue
			}
			next += s.accept_shared_batch(fds[idx], workers, next)
		}
	}
}

// accept_shared_batch drains one shared listener up to the batch limit and
// returns how many connections it queued.
fn (mut s Server) accept_shared_batch(fd int, workers []&Worker, next int) int {
	mut accepted := 0
	for _ in 0 .. accept_batch {
		mut ip_buf := [64]u8{}
		mut ip_len := 0
		conn_fd := accept_fd(fd, &ip_buf[0], 64, &ip_len)
		if conn_fd < 0 {
			code := C.errno
			if code == C.EINTR {
				continue
			}
			return accepted
		}
		if !s.reserve_conn() {
			s.factory.refuse(conn_fd, s.opts)
			continue
		}
		w := workers[(next + accepted) % workers.len]
		accepted++
		w.enqueue_conn(conn_fd, ip_buf, ip_len)
	}
	return accepted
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
		s.close_shared_listeners()
		for mut w in workers {
			w.close_listeners(mut w.loop)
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
	s.close_shared_listeners()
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
	// Concurrent shutdown callers all wait for the same quiescence, but only
	// one of them releases the workers; freeing twice would release the TLS
	// context and the protocol worker while the other caller still uses them.
	s.mu.lock()
	if s.quiesced {
		s.mu.unlock()
		return
	}
	s.quiesced = true
	for w in workers {
		w.free_tls()
	}
	s.mu.unlock()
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
