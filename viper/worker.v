module viper

#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>

import hub
import net
import sync.stdatomic
import time
import vix
import vix.adapter.kit

fn C.recv(fd i32, buf voidptr, len uint, flags i32) i32
fn C.send(fd i32, buf voidptr, len uint, flags i32) i32
fn C.fcntl(fd i32, cmd i32, arg voidptr) i32

// A Worker is one event loop and the connections it serves. The loop is the
// phase-9 hub, so a worker owns no backend and no timer heap of its own: it
// registers each accepted descriptor with its watch callbacks and reads the clock
// the hub already runs.
struct Worker {
mut:
	srv &Server
	// loop is the hub this worker runs. Its callbacks run on this worker's thread,
	// so the maps below are touched by one thread at a time.
	loop &hub.Hub = unsafe { nil }
	// conns is every connection this worker serves, keyed by the registration id
	// the watch and the timers carry.
	conns map[u64]&LoopConn
	// free holds the connections that finished, buffers and all, so the next one
	// that arrives reuses them instead of allocating a read buffer per request.
	free    []&LoopConn
	next_id u64
	stopped u64
}

// LoopConn is one connection on a worker's loop: the bytes read but not yet
// parsed, the bytes written but not yet sent, the parse state and the request the
// parser fills. Everything it needs is here, so a finished connection is recycled
// by resetting these fields and not by freeing them.
struct LoopConn {
mut:
	id     u64
	conn   &net.TcpConn = unsafe { nil }
	fd     int
	read   []u8
	filled int
	out    []u8
	sent   int
	// last is when the peer was last read from, in the loop's milliseconds, so a
	// timer that fires early re-arms instead of closing a connection that has just
	// been used.
	last        i64
	scan        HeadScan
	chunk       Chunked
	chunk_ready bool
	head_done   bool
	st          ConnState
	ctx         vix.Ctx
	scratch     &kit.Worker = unsafe { nil }
	closing     bool
}

// new_worker creates a worker with its own loop.
fn new_worker(srv &Server) !&Worker {
	mut w := &Worker{
		srv:   srv
		conns: map[u64]&LoopConn{}
	}
	// The loop hands its own worker back to every callback, because a callback
	// receives the loop and an id and nothing else.
	w.loop = hub.new(hub.HubOpts{
		user_data: voidptr(w)
	})!
	return w
}

// worker_of returns the worker a loop was created for.
fn worker_of(h &hub.Hub) &Worker {
	return unsafe { &Worker(h.user_data()) }
}

// worker_on_read is the read callback of every connection this package watches.
// The hub takes a plain function, so the state it needs comes back through the
// loop's user data.
fn worker_on_read(mut h hub.Hub, id u64) {
	w := worker_of(h)
	w.on_read(mut h, id)
}

// worker_on_write finishes a response the socket did not take at once.
fn worker_on_write(mut h hub.Hub, id u64) {
	w := worker_of(h)
	w.on_write(mut h, id)
}

// worker_on_timeout closes a connection whose peer stopped sending.
fn worker_on_timeout(mut h hub.Hub, id u64) {
	w := worker_of(h)
	w.on_timeout(mut h, id)
}

// run drives the loop until the worker is told to stop.
fn (mut w Worker) run() {
	w.loop.run() or {}
	stdatomic.store_u64(&w.stopped, 1)
}

// attach registers an accepted connection with this worker's loop and arms the
// idle timer. It runs on the worker thread, because a connection that arrives
// while the loop is turning would otherwise register a descriptor the backend is
// not watching yet.
fn (mut w Worker) attach(mut h hub.Hub, conn &net.TcpConn) ! {
	fd := conn.sock.handle
	if C.fcntl(fd, C.F_SETFL, voidptr(C.O_NONBLOCK)) != 0 {
		return error('viper: could not make a connection non-blocking')
	}
	mut c := if w.free.len > 0 { w.free.pop() } else { w.new_conn() }
	c.id = w.next_id
	w.next_id++
	c.conn = conn
	c.fd = fd
	c.last = h.now()
	c.st.raw.remote_addr = peer_addr(conn)
	w.conns[c.id] = c
	h.watch(hub.Watch{
		id:       c.id
		fd:       fd
		read:     true
		on_read:  worker_on_read
		on_write: worker_on_write
	}) or {
		w.finish(mut h, mut c)
		return err
	}
	stdatomic.add_u64(&w.srv.conns, 1)
	h.add_timer(c.id, c.last + ms_of(w.srv.opts.idle_timeout), worker_on_timeout)
}

// new_conn allocates a connection and the buffers it keeps for as long as the
// worker reuses it.
fn (w &Worker) new_conn() &LoopConn {
	return &LoopConn{
		read:    []u8{len: w.srv.opts.read_buffer}
		out:     []u8{cap: w.srv.opts.write_buffer}
		scan:    new_head_scan()
		scratch: kit.new_worker()
	}
}

// on_read takes what the peer sent and answers every complete request in it.
fn (mut w Worker) on_read(mut h hub.Hub, id u64) {
	mut c := w.conns[id] or { return }
	if c.closing {
		w.finish(mut h, mut c)
		return
	}
	space := c.read.len - c.filled
	if space == 0 {
		// The head or the body of the request does not fit in the buffer, and the
		// stage it reached names the status the client gets.
		w.refuse(mut h, mut c)
		return
	}
	n := int(C.recv(c.fd, unsafe { &u8(c.read.data) + c.filled }, uint(space), 0))
	if n <= 0 {
		if n < 0 {
			code := C.errno
			if code == C.EINTR || code == C.EAGAIN || code == C.EWOULDBLOCK {
				return
			}
		}
		w.finish(mut h, mut c)
		return
	}
	c.filled += n
	c.last = h.now()
	w.serve(mut h, mut c)
}

// on_write finishes a response the socket could not take at once and then
// answers whatever the peer pipelined behind it.
fn (mut w Worker) on_write(mut h hub.Hub, id u64) {
	mut c := w.conns[id] or { return }
	if !w.flush(mut h, mut c) {
		return
	}
	if c.closing {
		w.finish(mut h, mut c)
		return
	}
	if c.filled > 0 {
		w.serve(mut h, mut c)
	}
}

// on_timeout closes a connection whose peer stopped sending. A timer cannot be
// cancelled, so it re-arms itself when the connection was used after the deadline
// it was armed for.
fn (mut w Worker) on_timeout(mut h hub.Hub, id u64) {
	mut c := w.conns[id] or { return }
	timeout := if c.filled > 0 { w.srv.opts.header_timeout } else { w.srv.opts.idle_timeout }
	deadline := c.last + ms_of(timeout)
	if h.now() < deadline {
		h.add_timer(id, deadline, worker_on_timeout)
		return
	}
	w.finish(mut h, mut c)
}

// serve parses and answers the requests in the buffer, and stops when the buffer
// holds only part of one or when the output is already backed up.
fn (mut w Worker) serve(mut h hub.Hub, mut c LoopConn) {
	for {
		code := c.scan.feed(c.read[..c.filled], mut c.st.raw, w.srv.limits)
		if code < 0 {
			w.fail(mut h, mut c, code)
			return
		}
		if code != head_complete {
			break
		}
		mut body_end := c.scan.body_at
		mut consumed := c.scan.body_at
		if c.scan.chunked {
			if !c.chunk_ready {
				c.chunk = new_chunked(c.scan.body_at)
				c.chunk_ready = true
			}
			c.chunk = chunk_feed(c.chunk, c.read[..c.filled], w.srv.limits) or {
				w.error(mut h, mut c, chunk_failure(err))
				return
			}
			if c.chunk.stage != .done {
				break
			}
			body_end = c.chunk.write
			// The trailers belong to no handler, but they are bytes of this
			// request: the next one starts after them.
			consumed = c.chunk.read
		} else if c.scan.length > 0 {
			if i64(c.filled - c.scan.body_at) < c.scan.length {
				break
			}
			body_end = c.scan.body_at + int(c.scan.length)
			consumed = body_end
		}
		// The body is a view of the read buffer, so the slice is not cloned into
		// the source: the request owns no bytes of its own.
		c.st.raw.source = vix.Buffered{
			data: unsafe { c.read[c.scan.body_at..body_end] }
		}
		c.scratch.seed(mut c.ctx)
		w.srv.app.serve_into(mut c.ctx, &c.st.raw)
		c.scratch.store(&c.ctx)
		if c.ctx.resp.takeover_mode() != .none {
			// A handler that took the connection writes its own bytes, so this loop
			// writes none and the descriptor ends here.
			w.finish(mut h, mut c)
			return
		}
		// The client is told the connection ends here, so a proxy in front of it
		// does not keep a socket the transport is about to close.
		close_after := c.scan.close
		if close_after && !kit.has_header(c.ctx.resp.headers, 'connection') {
			c.ctx.resp.headers << 'Connection: close\r\n'.bytes()
		}
		match c.ctx.resp.body {
			vix.Text {
				kit.write_response(mut c.out, &c.ctx, c.st.raw.method)
			}
			else {
				w.error(mut h, mut c, vix.fail(
					status:  500
					code:    'unsupported_body'
					message: 'this transport does not send file and stream bodies yet'
				))
				return
			}
		}
		// The next request starts where this one ended, so the bytes it left move
		// to the front and the parser starts over on them.
		remaining := c.filled - consumed
		if remaining > 0 {
			unsafe { vmemmove(&c.read[0], &c.read[consumed], remaining) }
		}
		c.filled = remaining
		c.scan = new_head_scan()
		c.chunk = Chunked{}
		c.chunk_ready = false
		c.head_done = false
		if close_after {
			c.closing = true
			break
		}
		// A peer that pipelines without reading would grow the output without
		// bound, so the loop stops serving until the socket takes what it has.
		if c.out.len - c.sent > w.srv.opts.write_buffer * 4 {
			break
		}
	}
	// A response that ends the connection is the last thing the peer reads, so the
	// descriptor closes as soon as the socket has taken it.
	if w.flush(mut h, mut c) && c.closing {
		w.finish(mut h, mut c)
	}
}

// flush writes what the socket takes and re-arms the interest. It reports whether
// the output is empty, which is when the caller may serve the next request.
fn (mut w Worker) flush(mut h hub.Hub, mut c LoopConn) bool {
	for c.sent < c.out.len {
		sent := int(C.send(c.fd, unsafe { &u8(c.out.data) + c.sent }, uint(c.out.len - c.sent),
			C.MSG_NOSIGNAL))
		if sent > 0 {
			c.sent += sent
			continue
		}
		code := C.errno
		if sent < 0 && code == C.EINTR {
			continue
		}
		if sent < 0 && (code == C.EAGAIN || code == C.EWOULDBLOCK) {
			break
		}
		w.finish(mut h, mut c)
		return false
	}
	done := c.sent >= c.out.len
	if done {
		c.out.clear()
		c.sent = 0
	}
	h.set_interest(c.id, !c.closing, !done) or { w.finish(mut h, mut c) }
	return done
}

// refuse answers a request that does not fit in the buffer with the status its
// stage names, and ends the connection.
fn (mut w Worker) refuse(mut h hub.Hub, mut c LoopConn) {
	err := if c.head_done {
		vix.fail(
			status:  413
			code:    'payload_too_large'
			message: 'the request body is larger than this transport reads'
		)
	} else {
		vix.fail(
			status:  431
			code:    'headers_too_large'
			message: 'the request head is larger than this transport reads'
		)
	}
	w.error(mut h, mut c, err)
}

// fail answers a request the parser refused with the status its reason names.
fn (mut w Worker) fail(mut h hub.Hub, mut c LoopConn, code int) {
	w.error(mut h, mut c, head_failure(code, w.srv.limits))
}

// error writes a transport answer and ends the connection after it.
fn (mut w Worker) error(mut h hub.Hub, mut c LoopConn, err vix.HttpError) {
	write_error(mut c.out, err)
	c.closing = true
	w.flush(mut h, mut c)
	w.finish(mut h, mut c)
}

// finish releases a connection: it leaves the loop, the socket closes and the
// object, with its buffers, waits for the next connection to arrive.
fn (mut w Worker) finish(mut h hub.Hub, mut c LoopConn) {
	h.unwatch(c.id) or {}
	if c.id !in w.conns {
		return
	}
	w.conns.delete(c.id)
	stdatomic.sub_u64(&w.srv.conns, 1)
	c.conn.close() or {}
	c.conn = unsafe { nil }
	c.fd = 0
	c.filled = 0
	c.out.clear()
	c.sent = 0
	c.scan = new_head_scan()
	c.chunk = Chunked{}
	c.chunk_ready = false
	c.head_done = false
	c.closing = false
	c.ctx.reset()
	w.free << c
}

// close_all ends every connection this worker serves and stops its loop. It runs
// on the worker thread, so no request is ever in flight when it is called: a
// handler that was running when the shutdown was posted has already answered.
fn (mut w Worker) close_all(mut h hub.Hub) {
	ids := w.conns.keys()
	for id in ids {
		mut c := w.conns[id] or { continue }
		// A response the socket has not taken yet gets one last chance: the client
		// asked for it before the shutdown, and it costs one syscall.
		w.flush(mut h, mut c)
		w.finish(mut h, mut c)
	}
	h.stop()
}

// ms_of turns a duration into the milliseconds the loop's clock counts.
fn ms_of(d time.Duration) i64 {
	if d <= 0 {
		return 0
	}
	return i64((d + time.millisecond - 1) / time.millisecond)
}
