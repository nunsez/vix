module viper

import hub
import net
import sync
import sync.stdatomic
import time
import vix
import vix.adapter.kit
import vix.internal.addr as vaddr
import vix.internal.cpu
import vix.internal.heap as vheap

const err_prefix = 'vix/viper: '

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
		return error('${err_prefix}Options.addr is required; pass it to viper.new')
	}
	if (opts.tls_cert == '') != (opts.tls_key == '') {
		if opts.tls_cert == '' {
			return error('${err_prefix}Options.tls_key requires Options.tls_cert')
		}
		return error('${err_prefix}Options.tls_cert requires Options.tls_key')
	}
}

// new returns the viper transport for `App.run`, configured with `opts`:
//
//	app.run(viper.new(addr: ':8080', max_conns: 2048))!
//
// The application keeps the settings it owns — `App.configure`, the environment,
// the signals, the graceful stop and the hub loop — and passes them to `App.run`;
// `Options` carries the transport's listener address, buffers, connection limit,
// timeouts and TLS certificate pair.
pub fn new(opts Options) vix.Server {
	return &Server{
		opts: opts.resolved()
	}
}

// server is the transport `App.run` drives. It is internal: the public entry
// point is `new`, because viper's settings are the transport's own and not the
// adapter contract's. `run` owns the accept loop and `shutdown` closes the
// listener, which unblocks it.
@[heap]
struct Server {
mut:
	mu              sync.Mutex
	app             &vix.App = unsafe { nil }
	opts            Options
	limits          vix.Limits
	body_buffer_max int
	listener        &net.TcpListener = unsafe { nil }
	stopping        u64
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
}

// bound_addr returns the address the transport listens on, which a test needs
// when it asked for a port the operating system chose.
fn (mut s Server) bound_addr() string {
	s.mu.lock()
	listener := s.listener
	s.mu.unlock()
	if isnil(listener) {
		return ''
	}
	addr := listener.addr() or { return '' }
	return addr.str()
}

// live returns how many connections the transport is still serving when it has a
// connection limit. An unlimited transport keeps no counter and reports zero.
fn (s &Server) live() int {
	return int(stdatomic.load_u64(&s.conns))
}

// reserve_conn takes a connection slot when the transport has a limit. It reports
// whether the connection may be served. The accept loop is the only writer of
// `conns`, so one add-first operation reserves the slot and rolls it back when
// the limit is already reached; an unlimited transport reserves nothing.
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

// prepare binds the listener and creates the workers without starting the loops.
// `App.run` calls it before it starts the hub thread, so every shared loop gets
// its transport while it is still idle; `run` also calls it for direct users.
fn (mut s Server) prepare(app &vix.App, opts vix.Options) ! {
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
	// reported before a port is taken.
	listener := listen(addr) or {
		s.mu.unlock()
		s.close_prepared_workers()
		return err
	}
	s.listener = listener
	s.prepared = true
	s.mu.unlock()
}

// close_prepared_workers releases loops created before `run` started them. Shared
// loops belong to the application's hub and are left untouched.
fn (mut s Server) close_prepared_workers() {
	for w in s.workers {
		if w.owned_loop {
			w.loop.close()
		}
		w.free_tls()
	}
	s.workers.clear()
}

fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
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
	listener := s.listener
	if isnil(listener) {
		s.mu.unlock()
		return error('${err_prefix}server is not prepared')
	}
	s.running = true
	s.loops_started = true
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
		listener.close() or {}
		s.mu.lock()
		s.running = false
		s.mu.unlock()
	}
	mut next := 0
	mut backoff := time.Duration(0)
	for {
		// The accepted `TcpConn` outlives the accept loop call and is freed when the
		// connection closes, so under `-prealloc` it must live on the ordinary heap.
		mut scope := vheap.begin()
		mut conn := listener.accept() or {
			scope.end()
			if stdatomic.load_u64(&s.stopping) != 0 {
				return
			}
			// An accept can fail for a transient reason (a descriptor limit, a
			// connection aborted before accept). Back off instead of spinning on the
			// same error, and reset the delay after a successful accept.
			backoff = next_accept_backoff(backoff)
			time.sleep(backoff)
			continue
		}
		scope.end()
		backoff = 0
		// A handler that takes the connection reads it through `net`, which waits
		// for the socket with its timeout only when the connection is marked
		// non-blocking; the descriptor itself is made non-blocking on the worker.
		conn.is_blocking = false
		if !s.reserve_conn() {
			if s.opts.tls_cert == '' {
				mut out := []u8{cap: s.opts.write_buffer}
				mut date := kit.DateCache{}
				write_error(mut out, vix.fail(
					status:  503
					code:    'too_many_connections'
					message: 'the server is at its connection limit'
				), date.refresh())
				conn.write(out) or {}
			}
			// A TLS listener cannot answer a refused connection in plaintext: the
			// bytes would corrupt the client's handshake, so close it instead.
			conn.close() or {}
			vheap.release_ptr(conn)
			continue
		}
		w := workers[next % workers.len]
		next++
		// The connection is registered on the loop's own thread: the backend is
		// watched by that thread, so the descriptor enters it where it turns.
		w.enqueue_conn(conn)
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
// and returns. A request that is being served when the shutdown arrives finishes
// first: the close runs on the loop's thread, and the loop only reaches it between
// events. Under a future M:N scheduler the same wait is the join of the request
// tasks owned by the loop, not a thread handshake.
//
// The wait is bounded by `timeout`; an expired deadline returns an error and
// leaves the workers and their request memory allocated, because a handler may
// still be running on them.
fn (mut s Server) shutdown(timeout time.Duration) ! {
	deadline := time.sys_mono_now() + u64(if timeout > 0 { timeout } else { 0 })
	s.mu.lock()
	stdatomic.store_u64(&s.stopping, 1)
	if s.quiesced {
		s.mu.unlock()
		return
	}
	listener := s.listener
	mut workers := []&Worker{cap: s.workers.len}
	for w in s.workers {
		workers << w
	}
	if !s.loops_started {
		s.quiesced = true
		s.mu.unlock()
		if !isnil(listener) {
			listener.close() or {}
		}
		for w in workers {
			if w.owned_loop {
				w.loop.close()
			}
			w.free_tls()
		}
		return
	}
	post := !s.drain_started
	s.drain_started = true
	s.mu.unlock()
	if !isnil(listener) {
		listener.close() or {}
	}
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
// persistent error does not spin the accept loop or delay shutdown for long.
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

// listen binds the transport's address. An empty host means every interface; a
// host with a colon is an IPv6 literal.
fn listen(addr string) !&net.TcpListener {
	if addr == '' {
		return error('${err_prefix}Options.addr is required; pass it to viper.new')
	}
	host, port := split_addr(addr)!
	if host == '' {
		return net.listen_tcp(.ip, '0.0.0.0:${port}', net.ListenOptions{
			backlog: listen_backlog
		})
	}
	family := if host.contains(':') { net.AddrFamily.ip6 } else { net.AddrFamily.ip }
	return net.listen_tcp(family, '${host}:${port}', net.ListenOptions{
		backlog: listen_backlog
	})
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
