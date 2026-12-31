module http2

import hub
import vix
import vix.internal.heap as vheap
import vix.socket_server
import vix.http1

// H2Worker is the per-loop protocol state. It owns the HTTP/1 worker state used
// for the fallback protocol and the HTTP/2 options shared by all connections on
// the loop.
struct H2Worker {
mut:
	h1_factory      socket_server.ProtocolFactory
	h1_worker       voidptr
	h2_opts         Options
	body_buffer_max int
	executor        vix.TaskExecutor
	scratch_pool    &ScratchPool = unsafe { nil }
	tracker         &TaskTracker = unsafe { nil }
	free_mixed      []&MixedConn
}

const max_free_mixed = 256

// Factory implements the socket transport protocol factory for HTTP/2. It is
// mixed: TLS connections select by ALPN, plaintext connections select by the
// HTTP/2 client preface, and HTTP/1.1 is delegated to the http1 module.
struct Factory {
mut:
	opts         Options
	tracker      &TaskTracker = unsafe { nil }
	scratch_pool &ScratchPool = unsafe { nil }
}

fn new_factory(opts Options, tracker &TaskTracker, scratch_pool &ScratchPool) Factory {
	return Factory{
		opts:         opts
		tracker:      tracker
		scratch_pool: scratch_pool
	}
}

fn (f Factory) new_worker(opts socket_server.Options, body_buffer_max int) voidptr {
	mut w := &H2Worker{
		h1_factory:      http1.new_protocol_factory()
		h2_opts:         f.opts
		body_buffer_max: body_buffer_max
		executor:        f.opts.executor
		scratch_pool:    f.scratch_pool
		tracker:         f.tracker
	}
	if !isnil(w.scratch_pool) {
		w.scratch_pool.body_buffer_max = body_buffer_max
	}
	w.h1_worker = w.h1_factory.new_worker(opts, body_buffer_max)
	return voidptr(w)
}

fn (f Factory) free_worker(worker voidptr) {
	if isnil(worker) {
		return
	}
	mut w := unsafe { &H2Worker(worker) }
	if !isnil(w.h1_worker) {
		w.h1_factory.free_worker(w.h1_worker)
		w.h1_worker = unsafe { nil }
	}
	for s in w.free_mixed {
		vheap.release_ptr(s)
	}
	w.free_mixed.clear()
	vheap.release_ptr(w)
}

fn (f Factory) new_connection(worker voidptr, mut c socket_server.Connection, alpn string) !socket_server.Protocol {
	mut w := unsafe { &H2Worker(worker) }
	mut s := if w.free_mixed.len > 0 { w.free_mixed.pop() } else { &MixedConn{} }
	s.worker = w
	s.alpn = alpn
	s.is_tls = c.is_tls()
	s.delegate = socket_server.Protocol(unsafe { nil })
	if !s.is_tls {
		// Plaintext HTTP/1 connections can hand over to HTTP/2 with h2c Upgrade.
		c.set_upgrader(f, worker)
	}
	if alpn == 'h2' {
		s.select_h2(mut c)!
	} else if s.is_tls || alpn != '' {
		s.select_h1(mut c)!
	}
	return s
}

fn (f Factory) refuse(fd int, opts socket_server.Options) {
	http1.new_protocol_factory().refuse(fd, opts)
}

// MixedConn is the protocol state of a mixed listener connection. It picks h2 or
// HTTP/1.1 once and forwards every protocol callback to the selected state.
@[heap]
struct MixedConn {
mut:
	worker   &H2Worker = unsafe { nil }
	alpn     string
	is_tls   bool
	delegate socket_server.Protocol = socket_server.Protocol(unsafe { nil })
}

fn (mut s MixedConn) select_h2(mut c socket_server.Connection) ! {
	s.delegate = new_h2_connection(s.worker, mut c)!
}

fn (mut s MixedConn) select_h1(mut c socket_server.Connection) ! {
	s.delegate = s.worker.h1_factory.new_connection(s.worker.h1_worker, mut c, s.alpn)!
}

fn (mut s MixedConn) preface_matches(c &socket_server.Connection) bool {
	n := if c.filled < client_preface.len { c.filled } else { client_preface.len }
	for i in 0 .. n {
		if c.read[i] != client_preface[i] {
			return false
		}
	}
	return true
}

// h2_candidate reports whether the buffer starts with the HTTP/2 preface prefix.
// A malformed preface that still starts with it is routed to HTTP/2 so the
// connection fails with GOAWAY(PROTOCOL_ERROR) instead of falling back to HTTP/1.
fn (s &MixedConn) h2_candidate(c &socket_server.Connection) bool {
	prefix := 'PRI * HTTP/2.0'
	n := if c.filled < prefix.len { c.filled } else { prefix.len }
	for i in 0 .. n {
		if c.read[i] != prefix[i] {
			return false
		}
	}
	return true
}

// choose_plaintext selects the protocol for a plaintext connection once enough
// bytes have arrived. An HTTP/1 request line contains ` HTTP/1.`; a line with
// three fields and no HTTP/1 version is a malformed HTTP/2 preface and goes to
// HTTP/2 so the peer receives GOAWAY(PROTOCOL_ERROR).
fn (mut s MixedConn) choose_plaintext(mut c socket_server.Connection) !bool {
	if c.filled < client_preface.len && s.preface_matches(c) {
		return false
	}
	if c.filled >= client_preface.len && (s.preface_matches(c) || s.h2_candidate(c)) {
		s.select_h2(mut c)!
		return true
	}
	mut line_end := -1
	for i in 0 .. c.filled {
		if c.read[i] == `\n` {
			line_end = i
			break
		}
	}
	if line_end < 0 {
		if c.filled >= c.read.len {
			s.select_h1(mut c)!
			return true
		}
		return false
	}
	line := unsafe { c.read[..line_end].bytestr() }
	if line.contains(' HTTP/1.') {
		s.select_h1(mut c)!
		return true
	}
	mut spaces := 0
	for ch in line {
		if ch == ` ` {
			spaces++
		}
	}
	if spaces >= 2 {
		s.select_h2(mut c)!
	} else {
		s.select_h1(mut c)!
	}
	return true
}

fn (mut s MixedConn) choose(mut c socket_server.Connection) ! {
	if s.delegate != socket_server.Protocol(unsafe { nil }) {
		return
	}
	if s.is_tls {
		s.select_h1(mut c)!
		return
	}
	_ := s.choose_plaintext(mut c)!
}

fn (mut s MixedConn) on_data(mut c socket_server.Connection, mut h hub.Hub) ! {
	if s.delegate == socket_server.Protocol(unsafe { nil }) {
		if s.is_tls {
			s.select_h1(mut c)!
		} else if !s.choose_plaintext(mut c)! {
			return
		}
	}
	mut d := s.delegate
	d.on_data(mut c, mut h)!
}

fn (mut s MixedConn) on_write(mut c socket_server.Connection, mut h hub.Hub) ! {
	if s.delegate != socket_server.Protocol(unsafe { nil }) {
		mut d := s.delegate
		d.on_write(mut c, mut h)!
	}
}

fn (mut s MixedConn) on_full(mut c socket_server.Connection, mut h hub.Hub) bool {
	if s.delegate == socket_server.Protocol(unsafe { nil }) {
		if s.is_tls {
			s.select_h1(mut c) or { return false }
		} else {
			selected := s.choose_plaintext(mut c) or { return false }
			if !selected {
				if c.read.len < client_preface.len {
					c.grow_read(client_preface.len)
				}
				return true
			}
		}
	}
	mut d := s.delegate
	return d.on_full(mut c, mut h)
}

fn (s &MixedConn) is_read_idle() bool {
	if s.delegate == socket_server.Protocol(unsafe { nil }) {
		return true
	}
	return s.delegate.is_read_idle()
}

fn (mut s MixedConn) on_read_idle(mut c socket_server.Connection) {
	if s.delegate != socket_server.Protocol(unsafe { nil }) {
		mut d := s.delegate
		d.on_read_idle(mut c)
	}
}

fn (mut s MixedConn) on_close(mut c socket_server.Connection) {
	if s.delegate != socket_server.Protocol(unsafe { nil }) {
		mut d := s.delegate
		d.on_close(mut c)
		s.delegate = socket_server.Protocol(unsafe { nil })
	}
	if s.worker.free_mixed.len < max_free_mixed {
		s.worker.free_mixed << s
	} else {
		vheap.release_ptr(s)
	}
}

fn (mut s MixedConn) state_ptr() voidptr {
	if s.delegate != socket_server.Protocol(unsafe { nil }) {
		return s.delegate.state_ptr()
	}
	return voidptr(s)
}
