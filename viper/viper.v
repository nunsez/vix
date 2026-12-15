module viper

import hub
import net
import runtime
import strconv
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

// serve runs `app` on viper and returns when the application stops. It is the
// transport's entry point, and `opts` configures the transport itself:
//
//	viper.serve(mut app, max_conns: 2048)!
//
// The application keeps the settings it owns — `App.listen`, `App.configure`, the
// environment, the signals, the graceful stop and the hub loop — because viper
// hands itself to `App.run` as a transport and does not repeat them.
pub fn serve(mut app vix.App, opts Options) ! {
	mut s := &Server{
		opts: opts.resolved()
	}
	app.run(s)!
}

// server is the transport `App.run` drives. It is internal: the public entry
// point is `serve`, because viper's settings are the transport's own and not the
// adapter contract's. `run` owns the accept loop and `shutdown` closes the
// listener, which unblocks it.
@[heap]
struct Server {
mut:
	app              &vix.App = unsafe { nil }
	opts             Options
	limits           vix.Limits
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
	if s.listener == unsafe { nil } {
		return ''
	}
	addr := s.listener.addr() or { return '' }
	return addr.str()
}

// live returns how many connections the transport is still serving.
fn (s &Server) live() int {
	return int(stdatomic.load_u64(&s.conns))
}

fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	mut listener := listen(opts.addr)!
	s.app = app
	s.limits = opts.limits
	s.shutdown_timeout = opts.shutdown_timeout
	s.listener = listener
	defer {
		listener.close() or {}
	}
	// One loop per worker, and the application's worker count decides how many:
	// each loop owns its descriptors and its buffers, so two connections that are
	// ready at the same moment are answered at the same moment.
	count := if opts.workers == 0 { runtime.nr_cpus() } else { opts.workers }
	for _ in 0 .. count {
		w := new_worker(s)!
		s.workers << w
		spawn w.run()
	}
	mut next := 0
	for {
		mut conn := listener.accept() or {
			if stdatomic.load_u64(&s.stopping) != 0 {
				return
			}
			// A listener that is still open answers with an error only when the
			// accept itself failed, which is a connection the peer dropped before
			// it was accepted: the loop goes on rather than take the server down.
			continue
		}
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
		w := s.workers[next % s.workers.len]
		next++
		// The connection is registered on the loop's own thread: the backend is
		// watched by that thread, so the descriptor enters it where it turns.
		w.loop.post(fn [w, conn] (mut h hub.Hub) {
			w.attach(mut h, conn) or { conn.close() or {} }
		})
	}
}

// shutdown stops accepting and lets every loop close its connections and return.
// A request that is being served when the shutdown arrives finishes first: the
// close runs on the loop's thread, and the loop only reaches it between events.
fn (mut s Server) shutdown() ! {
	stdatomic.store_u64(&s.stopping, 1)
	if s.listener != unsafe { nil } {
		s.listener.close() or {}
	}
	for w in s.workers {
		w.loop.post(fn [w] (mut h hub.Hub) {
			w.close_all(mut h)
		})
	}
	deadline := time.sys_mono_now() + u64(s.shutdown_timeout)
	for w in s.workers {
		for stdatomic.load_u64(&w.stopped) == 0 {
			if time.sys_mono_now() >= deadline {
				return
			}
			time.sleep(time.millisecond)
		}
	}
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
