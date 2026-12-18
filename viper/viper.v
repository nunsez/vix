module viper

import hub
import net
import runtime
import strconv
import sync
import sync.stdatomic
import time
import vix
import vix.adapter.kit

const err_prefix = 'vix/viper: '

// The transport's defaults. A zero field of `Options` means "use the default",
// so a caller configures only what it cares about.
const default_read_buffer = 4 * 1024
const default_write_buffer = 16 * 1024
const default_max_conns = 1024
const default_idle_timeout = 60 * time.second
const default_header_timeout = 10 * time.second
const accept_backoff_min = 1 * time.millisecond
const accept_backoff_max = 100 * time.millisecond

// Options is the transport's configuration. It carries only what the transport
// decides: the buffers it owns, how many connections it serves at once, and how
// long it waits. The deployment settings — the address, the workers, the limits
// and the shutdown timeout — belong to the application and reach the transport
// through `App.run`, so there is one source for each value.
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
	write_buffer   int
	max_conns      int
	idle_timeout   time.Duration
	header_timeout time.Duration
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
	if r.max_conns <= 0 {
		r.max_conns = default_max_conns
	}
	if r.idle_timeout <= 0 {
		r.idle_timeout = default_idle_timeout
	}
	if r.header_timeout <= 0 {
		r.header_timeout = default_header_timeout
	}
	return r
}

// new returns the viper transport for `App.run`, configured with `opts`:
//
//	app.listen(':8080').run(viper.new(max_conns: 2048))!
//
// The application keeps the settings it owns — `App.listen`, `App.configure`, the
// environment, the signals, the graceful stop and the hub loop — and passes them
// to `App.run`; `Options` carries only the transport's own buffers, connection
// limit and timeouts.
pub fn new(opts Options) vix.Server {
	return &Server{
		opts: opts.resolved()
	}
}

// server is the transport `App.run` drives. It is internal: the public entry
// point is `serve`, because viper's settings are the transport's own and not the
// adapter contract's. `run` owns the accept loop and `shutdown` closes the
// listener, which unblocks it.
@[heap]
struct Server {
mut:
	mu               sync.Mutex
	app              &vix.App = unsafe { nil }
	opts             Options
	limits           vix.Limits
	body_buffer_max  int
	listener         &net.TcpListener = unsafe { nil }
	stopping         u64
	shutdown_timeout time.Duration
	// workers are the event loops, each on its own thread, and each owning the
	// connections it accepted. A connection is handed to one of them and never
	// moves, so its state is touched by one thread.
	workers []&Worker
	// conns is how many connections the workers are serving, which a shutdown and
	// a test read without stopping the loops.
	conns u64
}

// bound_addr returns the address the transport listens on, which a test needs
// when it asked for a port the operating system chose.
fn (mut s Server) bound_addr() string {
	s.mu.lock()
	listener := s.listener
	s.mu.unlock()
	if listener == unsafe { nil } {
		return ''
	}
	addr := listener.addr() or { return '' }
	return addr.str()
}

// live returns how many connections the transport is still serving.
fn (s &Server) live() int {
	return int(stdatomic.load_u64(&s.conns))
}

fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	if stdatomic.load_u64(&s.stopping) != 0 {
		return
	}
	mut listener := listen(opts.addr)!
	s.mu.lock()
	if stdatomic.load_u64(&s.stopping) != 0 {
		s.mu.unlock()
		listener.close() or {}
		return
	}
	s.app = app
	s.limits = opts.limits
	s.body_buffer_max = opts.body_buffer_max
	s.shutdown_timeout = opts.shutdown_timeout
	s.listener = listener
	// One loop per worker, and the application's worker count decides how many:
	// each loop owns its descriptors and its buffers, so two connections that are
	// ready at the same moment are answered at the same moment.
	count := if opts.workers == 0 { runtime.nr_cpus() } else { opts.workers }
	mut start_failure := ?IError(none)
	for _ in 0 .. count {
		w := new_worker(s) or {
			start_failure = err
			break
		}
		s.workers << w
		spawn w.run()
	}
	if err := start_failure {
		s.listener = unsafe { nil }
		s.mu.unlock()
		listener.close() or {}
		s.stop_workers()
		return err
	}
	s.mu.unlock()
	defer {
		listener.close() or {}
	}
	mut next := 0
	mut backoff := time.Duration(0)
	for {
		mut conn := listener.accept() or {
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
		backoff = 0
		// A handler that takes the connection reads it through `net`, which waits
		// for the socket with its timeout only when the connection is marked
		// non-blocking; the descriptor itself is made non-blocking on the worker.
		conn.is_blocking = false
		if s.live() >= s.opts.max_conns {
			mut out := []u8{cap: s.opts.write_buffer}
			mut date := kit.DateCache{}
			write_error(mut out, vix.fail(
				status:  503
				code:    'too_many_connections'
				message: 'the server is at its connection limit'
			), date.refresh())
			conn.write(out) or {}
			conn.close() or {}
			continue
		}
		// Reserve the slot before the worker sees the connection: the attach runs
		// asynchronously, so a check of the live count alone would let the accept
		// loop take every connection that arrives while the worker is busy.
		stdatomic.add_u64(&s.conns, 1)
		w := s.workers[next % s.workers.len]
		next++
		// The connection is registered on the loop's own thread: the backend is
		// watched by that thread, so the descriptor enters it where it turns.
		w.loop.post(fn [w, conn] (mut h hub.Hub) {
			w.attach(mut h, conn) or {}
		})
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
		for stdatomic.load_u64(&w.stopped) == 0 {
			time.sleep(time.millisecond)
		}
	}
	s.workers.clear()
}

// shutdown stops accepting and lets every loop close its connections and return.
// A request that is being served when the shutdown arrives finishes first: the
// close runs on the loop's thread, and the loop only reaches it between events.
fn (mut s Server) shutdown() ! {
	s.mu.lock()
	stdatomic.store_u64(&s.stopping, 1)
	listener := s.listener
	mut workers := []&Worker{cap: s.workers.len}
	for w in s.workers {
		workers << w
	}
	s.mu.unlock()
	if listener != unsafe { nil } {
		listener.close() or {}
	}
	for w in workers {
		w.loop.post(fn [w] (mut h hub.Hub) {
			w.close_all(mut h)
		})
	}
	deadline := time.sys_mono_now() + u64(s.shutdown_timeout)
	for w in workers {
		for stdatomic.load_u64(&w.stopped) == 0 {
			if time.sys_mono_now() >= deadline {
				return
			}
			time.sleep(time.millisecond)
		}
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

// listen binds the address the application asked for. An empty host means every
// interface; a host with a colon is an IPv6 literal, as `App.listen` documents.
fn listen(addr string) !&net.TcpListener {
	if addr == '' {
		return error('${err_prefix}no listen address; call App.listen or set VIX_ADDR')
	}
	host, port := split_addr(addr)!
	if host == '' {
		return net.listen_tcp(.ip, '0.0.0.0:${port}', net.ListenOptions{})
	}
	family := if host.contains(':') { net.AddrFamily.ip6 } else { net.AddrFamily.ip }
	return net.listen_tcp(family, '${host}:${port}', net.ListenOptions{})
}

// split_addr splits a listen address into a host and a port. The port is always
// last, so the last colon separates it; a bracketed host is an IPv6 literal and
// its brackets are dropped.
fn split_addr(addr string) !(string, int) {
	mut host := ''
	mut port_text := ''
	if addr.starts_with('[') {
		end := addr.index(']') or {
			return error('${err_prefix}cannot parse listen address "${addr}"')
		}
		host = addr[1..end]
		rest := addr[end + 1..]
		if !rest.starts_with(':') {
			return error('${err_prefix}cannot parse listen address "${addr}"')
		}
		port_text = rest[1..]
	} else {
		at := addr.last_index(':') or {
			return error('${err_prefix}cannot parse listen address "${addr}"')
		}
		host = addr[..at]
		port_text = addr[at + 1..]
	}
	port := strconv.parse_int(port_text, 10, 32) or {
		return error('${err_prefix}cannot parse the port of "${addr}"')
	}
	if port <= 0 || port > 65535 {
		return error('${err_prefix}the port of "${addr}" is out of range')
	}
	return host, port
}
