module viper

import net
import strconv
import sync
import sync.stdatomic
import time
import vix

const err_prefix = 'vix/viper: '

// The transport's defaults. A zero field of `Options` means "use the default",
// so a caller configures only what it cares about.
const default_read_buffer = 64 * 1024
const default_write_buffer = 16 * 1024
const default_max_conns = 1024
const default_idle_timeout = 60 * time.second
const default_header_timeout = 10 * time.second

// Options is the transport's configuration. It carries only what the transport
// decides: the buffers it owns, how many connections it serves at once, and how
// long it waits. The deployment settings — the address, the workers, the limits
// and the shutdown timeout — belong to the application and reach the transport
// through `App.run`, so there is one source for each value.
pub struct Options {
pub mut:
	read_buffer    int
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
//	viper.serve(mut app, viper.Options{ max_conns: 2048 })!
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
struct Server {
mut:
	opts             Options
	listener         &net.TcpListener = unsafe { nil }
	stopping         u64
	shutdown_timeout time.Duration
	// slots is every connection the transport is serving, so a shutdown can close
	// the idle ones and let the busy ones finish. The mutex guards the map, not
	// the connections: each slot carries its own state.
	lock  sync.Mutex
	slots map[int]&ConnSlot
}

// ConnSlot is one connection the transport is serving. `busy` is set while a
// request is in flight, so a shutdown closes an idle connection now and a busy one
// as soon as its response is written; `closing` tells the loop to stop reading.
struct ConnSlot {
	conn &net.TcpConn
mut:
	busy    u64
	closing u64
}

// register adds a connection to the ones the transport is serving, or refuses it
// when the transport is already at its limit.
fn (mut s Server) register(conn &net.TcpConn) ?&ConnSlot {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	if s.slots.len >= s.opts.max_conns {
		return none
	}
	slot := &ConnSlot{
		conn: conn
	}
	s.slots[conn.sock.handle] = slot
	return slot
}

// unregister forgets a connection the transport has finished with.
fn (mut s Server) unregister(slot &ConnSlot) {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	s.slots.delete(slot.conn.sock.handle)
}

// live returns how many connections the transport is still serving.
fn (mut s Server) live() int {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	return s.slots.len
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

fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	mut listener := listen(opts.addr)!
	s.lock.lock()
	s.listener = listener
	s.slots = map[int]&ConnSlot{}
	s.shutdown_timeout = opts.shutdown_timeout
	s.lock.unlock()
	defer {
		listener.close() or {}
	}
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
		spawn serve_conn(app, conn, s.opts, opts.limits, s)
	}
}

// shutdown stops accepting, closes the connections that are not mid-request and
// waits for the ones that are, up to the application's shutdown timeout. A
// connection that is closed between requests is the client's to retry: it was idle,
// so no response is lost.
fn (mut s Server) shutdown() ! {
	stdatomic.store_u64(&s.stopping, 1)
	s.lock.lock()
	listener := s.listener
	slots := s.slots.values()
	s.lock.unlock()
	if listener != unsafe { nil } {
		listener.close() or {}
	}
	// Every connection is told to stop reading first, so one that answers its
	// current request closes instead of waiting for the next.
	for slot in slots {
		stdatomic.store_u64(&slot.closing, 1)
	}
	for slot in slots {
		if stdatomic.load_u64(&slot.busy) == 0 {
			slot.conn.close() or {}
		}
	}
	deadline := time.sys_mono_now() + u64(s.shutdown_timeout)
	for s.live() > 0 {
		if time.sys_mono_now() >= deadline {
			return
		}
		time.sleep(2 * time.millisecond)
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
