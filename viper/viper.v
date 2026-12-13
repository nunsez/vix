module viper

import net
import strconv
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
	opts     Options
	listener &net.TcpListener = unsafe { nil }
	stopping u64
}

fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	mut listener := listen(opts.addr)!
	s.listener = listener
	defer {
		listener.close() or {}
	}
	mut gate := &Gate{}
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
		spawn serve_conn(app, conn, s.opts, opts.limits, gate)
	}
}

fn (mut s Server) shutdown() ! {
	stdatomic.store_u64(&s.stopping, 1)
	if s.listener != unsafe { nil } {
		s.listener.close() or {}
	}
}

// gate counts the connections the transport is serving, so that one over the
// limit is refused without a socket read. The counter lives in its own heap
// value because every worker thread shares it.
struct Gate {
mut:
	conns u64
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
