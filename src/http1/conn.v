module http1

import hub
import time
import vix
import vix.adapter.kit
import vix.socket_server
import vix.internal.heap as vheap

// max_free_conns caps the protocol's per-lane pool of finished connection
// objects, matching the transport pool so ordinary churn allocates neither.
const max_free_conns = 256

// max_request_line_size is the room the read-buffer ceiling keeps for the request
// line, which `max_header_size` does not count.
const max_request_line_size = 8 * 1024

// ConnState is the request a connection fills. It lives on the heap because the
// context keeps a pointer to it for the duration of the handler call.
struct ConnState {
mut:
	raw vix.RawRequest
}

// Conn is the HTTP/1 protocol state of one transport connection. The transport
// owns the socket, TLS session and buffers; this object owns parsing, the
// request context and the response state machine.
@[heap]
struct Conn {
mut:
	worker        &Worker = unsafe { nil }
	scan          HeadScan
	chunk         Chunked
	chunk_ready   bool
	head_done     bool
	continue_sent bool
	st            ConnState
	ctx           vix.Ctx
}

// Worker is the HTTP/1 protocol state of one transport event loop: the request
// scratch, the date cache and the pool of finished Conn objects.
struct Worker {
mut:
	date          kit.DateCache
	scratch_store vix.ScratchStore
	scratch       &kit.Worker = unsafe { nil }
	free          []&Conn
}

// Factory implements the socket_server protocol factory for HTTP/1.
struct Factory {}

fn (f Factory) new_worker(opts socket_server.Options, body_buffer_max int) voidptr {
	_ = opts
	mut w := &Worker{
		scratch: kit.new_worker(body_buffer_max: body_buffer_max)
	}
	return voidptr(w)
}

fn (f Factory) free_worker(worker voidptr) {
	if isnil(worker) {
		return
	}
	mut w := unsafe { &Worker(worker) }
	if !isnil(w.scratch) {
		w.scratch.free()
		vheap.release_ptr(w.scratch)
		w.scratch = unsafe { nil }
	}
	vheap.release_ptr(w)
}

fn (f Factory) new_connection(worker voidptr, mut t socket_server.Connection, alpn string) !socket_server.Protocol {
	_ = alpn
	mut w := unsafe { &Worker(worker) }
	mut s := if w.free.len > 0 { w.free.pop() } else { &Conn{} }
	s.worker = w
	s.scan = new_head_scan()
	s.chunk = Chunked{}
	s.chunk_ready = false
	s.head_done = false
	s.continue_sent = false
	s.st.raw = vix.RawRequest{}
	s.st.raw.loop = t.loop_ptr()
	s.st.raw.scratch = &w.scratch_store
	s.st.raw.remote_addr = t.remote_addr()
	s.st.raw.conn = t.conn_view()
	return s
}

fn (f Factory) refuse(fd int, opts socket_server.Options) {
	if opts.tls.cert == '' {
		mut out := []u8{cap: opts.write_buffer}
		mut date := kit.DateCache{}
		write_error(mut out, vix.fail(
			status:  503
			code:    'too_many_connections'
			message: 'the server is at its connection limit'
		), date.refresh())
		socket_server.write_all_fd(fd, out)
	}
	socket_server.close_fd(fd)
}

fn (mut s Conn) on_data(mut c socket_server.Connection, mut h hub.Hub) ! {
	w := s.worker
	w.date.refresh()
	limits := c.limits()
	// One clock reading per event, shared by every request in the buffer, and only
	// when the application set a deadline: with no `request_timeout` the core never
	// reads the clock, so neither does the transport.
	s.st.raw.now = if limits.request_timeout > 0 { time.sys_mono_now() } else { 0 }
	for {
		mut throttled := false
		for {
			code := s.scan.feed(c.read[..c.filled], mut s.st.raw, limits)
			if code < 0 {
				s.fail(mut c, mut h, code)
				return
			}
			if code != head_complete {
				break
			}
			// The head is parsed, so what the buffer holds from here is a body: the
			// buffer may grow to the body ceiling and a request that cannot fit is a 413
			// and not a 431.
			s.head_done = true
			if s.scan.expect_continue && !s.continue_sent {
				s.continue_sent = true
				over_limit := !s.scan.chunked && s.scan.length > limits.max_body_size
				complete := !s.scan.chunked && i64(c.filled - s.scan.body_at) >= s.scan.length
				if !over_limit && !complete {
					c.acquire_out()
					c.out << 'HTTP/1.1 100 Continue\r\n\r\n'.bytes()
				}
			}
			mut body_end := s.scan.body_at
			mut consumed := s.scan.body_at
			if s.scan.chunked {
				if !s.chunk_ready {
					s.chunk = new_chunked_after_head(s.scan.body_at, s.scan.count,
						s.st.raw.headers.len)
					s.chunk_ready = true
				}
				s.chunk = chunk_feed(s.chunk, c.read[..c.filled], limits) or {
					s.error(mut c, mut h, chunk_failure(err))
					return
				}
				if s.chunk.stage != .done {
					s.compact_chunked(mut c)
					break
				}
				body_end = s.chunk.write
				// The trailers belong to no handler, but they are bytes of this
				// request: the next one starts after them.
				consumed = s.chunk.read
			} else if s.scan.length > 0 {
				// The limit is checked against the declared length, so a body over it is
				// refused before a byte of it is read.
				if s.scan.length > limits.max_body_size {
					s.refuse(mut c, mut h)
					return
				}
				if i64(c.filled - s.scan.body_at) < s.scan.length {
					break
				}
				body_end = s.scan.body_at + int(s.scan.length)
				consumed = body_end
			}
			// The body is a view of the read buffer, so the slice is not cloned into
			// the source: the request owns no bytes of its own.
			s.st.raw.source = vix.Buffered{
				data: unsafe { c.read[s.scan.body_at..body_end] }
			}
			if s.try_h2c(mut c, mut h, consumed) {
				return
			}
			w.scratch.seed(mut s.ctx)
			c.app().serve_into(mut s.ctx, &s.st.raw)
			w.scratch.store(&s.ctx)
			mode := s.ctx.resp.takeover_mode()
			if mode != .none {
				// The handler owns the descriptor: the transport writes no response, and
				// only a takeover closes it.
				s.ctx.clear_after_response()
				c.take(mut h, mode == .takeover)
				return
			}
			// The client is told the connection ends here, so a proxy in front of it
			// does not keep a socket the transport is about to close.
			close_after := s.scan.close || s.ctx.resp.closes_connection()
			if close_after {
				s.ctx.resp.close_connection()
			}
			match s.ctx.resp.body {
				vix.Text, vix.Bytes, vix.BytesView {
					s.write_in_memory_response(mut c, w.date.cached())
				}
				vix.File {
					if !s.file(mut c, mut h) {
						s.ctx.clear_after_response()
						return
					}
				}
				vix.Stream {
					// Capture the response shape before stream: a stream with a body takes
					// the connection and clears the context through recycle.
					with_body := !kit.bodyless(s.ctx.resp.status)
						&& !kit.is_head(s.st.raw.method)
					s.stream(mut c, mut h)
					if with_body {
						s.ctx.clear_after_response()
						return
					}
				}
			}
			s.ctx.clear_after_response()
			// The next request starts where this one ended, so the bytes it left move
			// to the front and the parser starts over on them.
			remaining := c.filled - consumed
			if remaining > 0 {
				unsafe { vmemmove(&c.read[0], &c.read[consumed], remaining) }
			}
			c.filled = remaining
			s.scan = new_head_scan()
			s.chunk = Chunked{}
			s.chunk_ready = false
			s.head_done = false
			s.continue_sent = false
			if close_after {
				c.closing = true
				break
			}
			// A peer that pipelines without reading would grow the output without
			// bound, so the loop stops serving until the socket takes what it has.
			if c.out.len - c.sent > c.opts().write_buffer * 4 {
				throttled = true
				break
			}
		}
		// A response that ends the connection is the last thing the peer reads, so the
		// descriptor closes as soon as the socket has taken it.
		if !c.flush(mut h) {
			return
		}
		if c.closing {
			c.finish(mut h)
			return
		}
		// The output threshold stops the inner loop so a peer that pipelines without
		// reading cannot grow the buffer without bound. If the socket took the whole
		// buffer at once, no writable event will arrive to resume the remaining
		// requests, so continue serving them here.
		if !throttled || c.filled == 0 {
			return
		}
	}
}

// compact_chunked moves the still-encoded bytes of a partial chunk down to the
// end of the decoded body, so a chunked body whose framing is much larger than
// its payload does not fill the read buffer with consumed chunk headers.
fn (mut s Conn) compact_chunked(mut c socket_server.Connection) {
	old_read := s.chunk.read
	if c.filled <= old_read || s.chunk.write >= old_read {
		return
	}
	remaining := c.filled - old_read
	unsafe {
		vmemmove(&u8(c.read.data) + s.chunk.write, &u8(c.read.data) + old_read, remaining)
	}
	delta := s.chunk.write - old_read
	s.chunk.line += delta
	s.chunk.scanned += delta
	s.chunk.read = s.chunk.write
	c.filled = s.chunk.write + remaining
}

fn (mut s Conn) on_write(mut c socket_server.Connection, mut h hub.Hub) ! {
	if c.closing {
		c.finish(mut h)
		return
	}
	if c.filled > 0 {
		s.on_data(mut c, mut h)!
	}
}

fn (mut s Conn) on_full(mut c socket_server.Connection, mut h hub.Hub) bool {
	limits := c.limits()
	ceiling := if s.head_done {
		if s.scan.chunked {
			s.scan.body_at + int(limits.max_body_size) + int(limits.max_header_size) + 16
		} else {
			s.scan.body_at + int(limits.max_body_size)
		}
	} else {
		int(limits.max_header_size) + max_request_line_size + 2
	}
	if c.read.len >= ceiling {
		s.refuse(mut c, mut h)
		return false
	}
	mut next := c.read.len * 2
	if s.head_done && !s.scan.chunked && s.scan.length > 0 {
		need64 := i64(s.scan.body_at) + s.scan.length
		mut need := if need64 > i64(ceiling) { ceiling } else { int(need64) }
		// Jump straight to the body end only up to the keep cap. A slow client
		// that declares a huge body and then stops sending must not pin that
		// capacity on a half-read connection; larger bodies double from here.
		direct_cap := c.read_keep_cap()
		if need > direct_cap {
			need = direct_cap
		}
		if need > next {
			next = need
		}
	}
	if next > ceiling {
		next = ceiling
	}
	if next <= c.read.len {
		s.refuse(mut c, mut h)
		return false
	}
	c.grow_read(next)
	return true
}

fn (s &Conn) is_read_idle() bool {
	return !s.head_done && !s.chunk_ready
}

fn (mut s Conn) on_read_idle(mut c socket_server.Connection) {
	_ = c
	clear_raw_views(mut s.st.raw)
}

fn (s &Conn) state_ptr() voidptr {
	return voidptr(s)
}

fn (mut s Conn) on_close(mut c socket_server.Connection) {
	_ = c
	s.ctx.clear_after_response()
	clear_raw_views(mut s.st.raw)
	s.st.raw.conn = vix.Conn(unsafe { nil })
	s.st.raw.remote_addr = ''
	s.scan = new_head_scan()
	s.chunk = Chunked{}
	s.chunk_ready = false
	s.head_done = false
	s.continue_sent = false
	mut w := s.worker
	if w.free.len >= max_free_conns {
		vheap.release_ptr(s)
		return
	}
	vheap.grow(mut w.free, w.free.len + 1)
	w.free << s
}

// clear_raw_views drops slices the parser borrowed from the read buffer, so an
// idle connection does not keep a returned buffer alive. `remote_addr` is not a
// read-buffer view: it points into the transport connection's inline buffer and
// stays valid across keep-alive requests until the connection is recycled.
fn clear_raw_views(mut raw vix.RawRequest) {
	raw.method = []u8{}
	raw.path = []u8{}
	raw.query = []u8{}
	raw.headers = []u8{}
	raw.source = vix.Buffered{}
}

// new_protocol_factory returns the HTTP/1 protocol factory so a mixed-protocol
// server can delegate HTTP/1 connections to this module.
pub fn new_protocol_factory() socket_server.ProtocolFactory {
	return Factory{}
}
