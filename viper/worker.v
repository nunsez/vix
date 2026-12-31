module viper

#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include "writev.h"

import hub
import io
import net
import sync
import sync.stdatomic
import time
import vix
import vix.internal.bytes as vbytes
import vix.adapter.kit
import vix.internal.heap as vheap

// viper_id_bit keeps the transport's registration ids out of the range the hub
// hands to its own clients. A shared loop keeps both kinds in one id map, so
// the two counters must never meet. The remaining bits carry the worker's slot
// on the loop and the connection number: the listener id has no connection
// number, and connections start at one. This keeps ids unique when several
// servers share one loop.
const viper_id_bit = u64(1) << 63
const viper_slot_shift = 43
const viper_slot_limit = u64(1) << 20
const viper_conn_mask = (u64(1) << viper_slot_shift) - 1
const viper_slot_mask = (viper_slot_limit - 1) << viper_slot_shift

// accept_batch is how many connections one listener event accepts before the
// loop turns to timers and the other descriptors, so a connection burst cannot
// starve them.
const accept_batch = 64

// stream_terminator ends a chunked body, and its absence is how a client learns
// that a producer failed after the head was already on the wire.
const stream_terminator = '0\r\n\r\n'

// max_request_line_size is the room the read-buffer ceiling keeps for the request
// line, which `max_header_size` does not count.
const max_request_line_size = 8 * 1024

fn C.recv(fd i32, buf voidptr, len uint, flags i32) i32
fn C.send(fd i32, buf voidptr, len uint, flags i32) i32
fn C.viper_send_parts(fd i32, head voidptr, head_len uint, body voidptr, body_len uint) i64
fn C.shutdown(fd i32, how i32) i32
fn C.vix_tls_poll(fd int, write int, timeout_ms int) int

fn new_viper_conn() &ViperConn {
	return &ViperConn{}
}

// max_free_conns caps the per-lane pool of finished connection objects. A small
// pool absorbs ordinary churn without an allocation per connection; a burst of
// thousands of short connections drops the excess objects instead of pinning
// their context and connection state for the process lifetime.
const max_free_conns = 256

// read_pool_keep_cap is the largest read buffer a lane keeps for reuse. It is
// deliberately larger than the initial read_buffer: a request body (the arena
// JSON corpus averages ~13 KiB, the 8gbit upload is 100 KiB) grows the buffer
// past 4 KiB, and dropping it on every request would allocate and copy the body
// again on the next one. The pool's 512 KiB byte budget still bounds what one
// lane can retain, and idle connections hold no buffer at all.
const read_pool_keep_cap = 128 * 1024

// release_viper_conn returns the heap handle of a connection the hub closed.
fn release_viper_conn(conn hub.Conn) {
	mut c := conn
	if mut c is ViperConn {
		c.release()
	}
}

// LoopState is the transport state of one hub loop. Several servers can share
// the loop, so the callbacks resolve the worker from the slot encoded in the
// registration id instead of assuming one worker owns the loop.
struct LoopState {
mut:
	workers []&Worker
}

// A Worker is one event loop and the connections it serves. The loop is the
// phase-9 hub, so a worker owns no backend and no timer heap of its own: it
// registers each accepted descriptor with its watch callbacks and reads the clock
// the hub already runs.
struct Worker {
mut:
	srv &Server
	// state is the transport state of the loop this worker serves, and
	// listener_id is the worker's registration id on that loop.
	state       &LoopState = unsafe { nil }
	listener_id u64
	// tls is this worker's TLS configuration, nil when TLS is disabled. It is
	// created before the loop starts and freed after the loop stops, so the
	// handshake path owns the RNG and the certificate without a lock.
	tls &TlsConfig = unsafe { nil }
	// loop is the hub this worker runs. Its callbacks run on this worker's thread,
	// so the maps below are touched by one thread at a time.
	loop &hub.Hub = unsafe { nil }
	// owned_loop is true when the worker created its own loop and runs it on a
	// thread it started; a shared pool loop is run by the application's hub thread.
	owned_loop bool
	// conns is every connection this worker serves, keyed by the registration id
	// the watch and the timers carry.
	conns map[u64]&LoopConn
	// free holds the connections that finished, so the next one that arrives reuses
	// the connection object instead of allocating one per request.
	free    []&LoopConn
	next_id u64 = 1
	// made counts the connection objects this worker allocated, so a test can see
	// that a later connection reused an earlier one.
	made    int
	stopped u64
	// listener_fd is the listening socket this worker accepts from on Linux,
	// where every worker has its own SO_REUSEPORT socket. It stays -1 on a
	// platform whose accept loop hands connections to the workers through
	// `incoming`.
	listener_fd         int = -1
	listener_registered bool
	listener_paused     bool
	accept_backoff      time.Duration
	// incoming is the fallback handoff for a platform whose SO_REUSEPORT does not
	// balance connections: the accept thread appends accepted descriptors and
	// posts one persistent wake closure, and the loop drains the queue. On Linux
	// the loops accept directly and this queue is never used.
	incoming_lock sync.Mutex
	incoming      []Incoming
	incoming_off  int
	wake_attach   fn (mut hub.Hub) = unsafe { nil }
	// date is the worker's `Date` header cache, refreshed once per event from the
	// loop clock and copied into every response this worker writes.
	date kit.DateCache
	// scratch_store is the worker's reusable request scratch. The loop serves one
	// request at a time, so every connection on it shares the store sequentially
	// and the core enters and leaves it per request without a lock.
	scratch_store vix.ScratchStore
	// scratch is the reusable kit scratch (response header block, body buffer and
	// request slices) of this lane. The loop serves one request at a time, so one
	// instance is enough and every connection borrows it sequentially.
	scratch &kit.Worker = unsafe { nil }
	// read_pool and out_pool lend byte buffers to connections while they are
	// active; idle connections hold none of them.
	read_pool BytePool
	out_pool  BytePool
}

// Incoming is one accepted descriptor waiting for its worker on a platform
// that hands connections across threads. The peer IP travels with it, so the
// worker attaches the connection without a getpeername call.
struct Incoming {
	fd     int
	ip     [64]u8
	ip_len int
}

// LoopConn is one connection on a worker's loop: the bytes read but not yet
// parsed, the bytes written but not yet sent, the parse state and the request the
// parser fills. Everything it needs is here, so a finished connection is recycled
// by resetting these fields and not by freeing them.
@[heap]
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
	last          i64
	scan          HeadScan
	chunk         Chunked
	chunk_ready   bool
	head_done     bool
	continue_sent bool
	st            ConnState
	ctx           vix.Ctx
	// remote_buf holds the accepted peer address inline, so `raw.remote_addr` is
	// a view of the connection and not a heap string allocated on every accept.
	// 46 bytes covers an IPv6 literal with room to spare; a longer value is
	// truncated rather than allocated.
	remote_buf [46]u8
	remote_len int
	read_held  bool
	out_held   bool
	// vconn is the connection a handler may take, and it is a view of the one the
	// transport accepted: a connection that is never taken costs no allocation and
	// no copy of the socket.
	vconn   &ViperConn = unsafe { nil }
	closing bool
	// tls is the session of a TLS connection; nil for plaintext. It is owned by
	// the loop until a handler takes or detaches the connection, then moved to
	// vconn.
	tls &TlsConn = unsafe { nil }
}

// ViperConn is the connection of a request as a handler sees it. For plaintext
// it delegates to the `net` connection the transport accepted; for TLS it drives
// the non-blocking session with the same 30 s read and write timeouts, so a
// handler that took the connection cannot hang a worker for ever.
struct ViperConn {
mut:
	conn          &net.TcpConn = unsafe { nil }
	tls           &TlsConn     = unsafe { nil }
	tls_owned     bool
	tls_live      u64
	fd            int
	lock          sync.Mutex
	active        int
	closing       u64
	released      u64
	closed        bool
	read_timeout  time.Duration = net.tcp_default_read_timeout
	write_timeout time.Duration = net.tcp_default_write_timeout
}

fn (mut c ViperConn) finalize_locked() {
	if c.closed {
		return
	}
	c.closed = true
	stdatomic.store_u64(&c.closing, 1)
	stdatomic.store_u64(&c.tls_live, 0)
	tls := c.tls
	c.tls = unsafe { nil }
	conn := c.conn
	c.conn = unsafe { nil }
	if !isnil(tls) && c.tls_owned {
		tls.close_notify()
		tls.free()
		vheap.release_ptr(tls)
	}
	if !isnil(conn) {
		conn.close() or {}
		vheap.release_ptr(conn)
	}
}

// end_io decrements the in-flight operation count and finalizes a connection a
// concurrent close asked to stop once the last operation has left.
fn (mut c ViperConn) end_io() {
	c.lock.lock()
	c.active--
	if c.active == 0 && stdatomic.load_u64(&c.closing) != 0 && !c.closed {
		c.finalize_locked()
	}
	c.lock.unlock()
}

fn (mut c ViperConn) read(mut buf []u8) !int {
	if !isnil(c.tls) {
		return c.read_tls(mut buf)
	}
	if isnil(c.conn) {
		return error('viper: connection is closed')
	}
	return c.conn.read(mut buf)
}

fn (mut c ViperConn) read_tls(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	c.lock.lock()
	if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
		c.lock.unlock()
		return error('viper: connection is closed')
	}
	c.active++
	c.lock.unlock()
	defer {
		c.end_io()
	}
	timeout := c.read_timeout
	deadline := if timeout > 0 { time.sys_mono_now() + u64(timeout) } else { u64(0) }
	for {
		c.lock.lock()
		if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
			c.lock.unlock()
			return error('viper: connection is closed')
		}
		res := c.tls.read_into(&u8(buf.data), buf.len)
		fd := c.fd
		c.lock.unlock()
		match res.status {
			.ok {
				return res.n
			}
			.eof {
				return io.Eof{}
			}
			.want_read, .want_write {
				ms := tls_remaining_ms(deadline)
				if ms == -2 {
					return error('viper: read timed out')
				}
				write := if res.status == .want_write { 1 } else { 0 }
				if C.vix_tls_poll(fd, write, ms) < 0 {
					return error('viper: connection is closed')
				}
				if deadline != 0 && time.sys_mono_now() >= deadline {
					return error('viper: read timed out')
				}
			}
			else {
				return error('viper: TLS read failed')
			}
		}
	}
}

fn (mut c ViperConn) write(data []u8) !int {
	if !isnil(c.tls) {
		return c.write_tls(data)
	}
	if isnil(c.conn) {
		return error('viper: connection is closed')
	}
	return c.conn.write(data)
}

fn (mut c ViperConn) write_tls(data []u8) !int {
	if data.len == 0 {
		return 0
	}
	c.lock.lock()
	if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
		c.lock.unlock()
		return error('viper: connection is closed')
	}
	c.active++
	c.lock.unlock()
	defer {
		c.end_io()
	}
	timeout := c.write_timeout
	deadline := if timeout > 0 { time.sys_mono_now() + u64(timeout) } else { u64(0) }
	mut sent := 0
	for sent < data.len {
		c.lock.lock()
		if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
			c.lock.unlock()
			return error('viper: connection is closed')
		}
		res := c.tls.write_from(unsafe { &u8(data.data) + sent }, data.len - sent)
		fd := c.fd
		c.lock.unlock()
		match res.status {
			.ok {
				if res.n <= 0 {
					c.close() or {}
					return error('viper: TLS write failed')
				}
				sent += res.n
			}
			.want_write, .want_read {
				ms := tls_remaining_ms(deadline)
				if ms == -2 {
					c.close() or {}
					return error('viper: write timed out')
				}
				write := if res.status == .want_write { 1 } else { 0 }
				if C.vix_tls_poll(fd, write, ms) < 0 {
					c.close() or {}
					return error('viper: connection is closed')
				}
				if deadline != 0 && time.sys_mono_now() >= deadline {
					c.close() or {}
					return error('viper: write timed out')
				}
			}
			else {
				// A TLS write that failed may have a pending record inside mbedtls;
				// closing keeps a later write from reusing that state with new bytes.
				c.close() or {}
				return error('viper: TLS write failed')
			}
		}
	}
	return sent
}

fn (mut c ViperConn) close() ! {
	c.lock.lock()
	if c.closed {
		c.lock.unlock()
		return
	}
	if c.active == 0 {
		c.finalize_locked()
		c.lock.unlock()
		return
	}
	stdatomic.store_u64(&c.closing, 1)
	fd := c.fd
	c.lock.unlock()
	if fd >= 0 {
		C.shutdown(fd, C.SHUT_RDWR)
	}
}

// codec returns the hub codec of a TLS connection. A plaintext view returns a
// nil interface so the hub keeps its raw socket path; the check runs once at
// attach, not per event.
fn (c &ViperConn) codec() hub.Codec {
	if stdatomic.load_u64(&c.tls_live) == 0 {
		return hub.Codec(unsafe { nil })
	}
	return hub.Codec(c)
}

// read_nonblock is the hub.Codec read step: it decrypts as much plaintext as the
// socket already has, without blocking the loop.
fn (mut c ViperConn) read_nonblock(mut buf []u8) hub.CodecResult {
	if buf.len == 0 {
		return hub.CodecResult{ status: .want_read }
	}
	c.lock.lock()
	if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
		c.lock.unlock()
		return hub.CodecResult{ status: .failed }
	}
	res := c.tls.read_into(&u8(buf.data), buf.len)
	c.lock.unlock()
	return res
}

// write_nonblock is the hub.Codec write step. A partial acceptance is reported
// as `ok` with the count, and the next call reports would-block.
fn (mut c ViperConn) write_nonblock(data []u8) hub.CodecResult {
	if data.len == 0 {
		return hub.CodecResult{ status: .ok }
	}
	c.lock.lock()
	if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
		c.lock.unlock()
		return hub.CodecResult{ status: .failed }
	}
	res := c.tls.write_from(data.data, data.len)
	c.lock.unlock()
	return res
}

fn (mut c ViperConn) has_pending() bool {
	c.lock.lock()
	if c.closed || isnil(c.tls) {
		c.lock.unlock()
		return false
	}
	pending := c.tls.has_pending()
	c.lock.unlock()
	return pending
}

fn (mut c ViperConn) want_read() bool {
	c.lock.lock()
	if c.closed || isnil(c.tls) {
		c.lock.unlock()
		return false
	}
	want := c.tls.want_read
	c.lock.unlock()
	return want
}

fn (mut c ViperConn) want_write() bool {
	c.lock.lock()
	if c.closed || isnil(c.tls) {
		c.lock.unlock()
		return false
	}
	want := c.tls.want_write
	c.lock.unlock()
	return want
}

// fd returns the descriptor the connection reads and writes. A loop watches a
// connection by its number, so a handler that detached it can hand it to `hub`
// and the loop owns the socket from then on.
fn (c &ViperConn) fd() int {
	return c.fd
}

fn (mut c ViperConn) set_read_timeout(d time.Duration) {
	c.read_timeout = d
	if !isnil(c.conn) {
		c.conn.set_read_timeout(d)
	}
}

fn (mut c ViperConn) set_write_timeout(d time.Duration) {
	c.write_timeout = d
	if !isnil(c.conn) {
		c.conn.set_write_timeout(d)
	}
}

// release returns the heap handle after the hub has closed the descriptor.
fn (mut c ViperConn) release() {
	if !stdatomic.compare_and_swap_u64(&c.released, 0, 1) {
		return
	}
	c.close() or {}
	vheap.release_ptr(&c)
}

// StreamWriter frames each chunk a producer writes and pushes it to the socket at
// once, because a stream is only useful if the client sees the bytes before the
// body ends.
struct StreamWriter {
mut:
	fd      int
	tls     &TlsConn = unsafe { nil }
	timeout time.Duration
	buf     []u8
}

// write sends one chunk and reports it as written. A zero-length chunk would end
// the body, so it is not written at all.
fn (mut w StreamWriter) write(chunk []u8) !int {
	if chunk.len == 0 {
		return 0
	}
	w.buf.clear()
	vbytes.append_hex_lower(mut w.buf, chunk.len)
	w.buf << `\r`
	w.buf << `\n`
	unsafe { w.buf.push_many(chunk.data, chunk.len) }
	w.buf << `\r`
	w.buf << `\n`
	if !isnil(w.tls) {
		if !w.tls.write_all_blocking(w.buf, w.timeout) {
			return error('viper: the client is gone')
		}
	} else if !write_all(w.fd, w.buf) {
		return error('viper: the client is gone')
	}
	return chunk.len
}

// write_all writes every byte of `data` to a descriptor, and reports whether it
// did. A stream runs on a blocking descriptor, so a short write is a failure and
// not a would-block.
fn write_all(fd int, data []u8) bool {
	mut sent := 0
	for sent < data.len {
		n := int(C.send(fd, unsafe { &u8(data.data) + sent }, uint(data.len - sent), C.MSG_NOSIGNAL))
		if n > 0 {
			sent += n
			continue
		}
		if n < 0 && C.errno == C.EINTR {
			continue
		}
		return false
	}
	return true
}

// produce_guarded runs a stream producer under a recover frame and reports whether
// it returned instead of panicking. A panic after the head is on the wire cannot
// become an error response, so the missing terminator is the only signal the client
// gets.
fn produce_guarded(mut writer StreamWriter, produce vix.StreamProducer) bool {
	mut completed := false
	stream_frame(mut writer, produce, &completed)
	return completed
}

fn stream_frame(mut writer StreamWriter, produce vix.StreamProducer, completed &bool) {
	defer {
		if msg := recover() {
			eprintln('vix/viper: panic in a stream producer: ${msg}')
		}
	}
	mut out := io.Writer(&writer)
	produce(mut out) or {
		eprintln('vix/viper: stream producer failed: ${err.msg()}')
		return
	}
	unsafe {
		*completed = true
	}
}

// free_tls releases this worker's TLS configuration and pooled memory after the
// loop stopped.
fn (mut w Worker) free_tls() {
	tls := w.tls
	w.tls = unsafe { nil }
	if !isnil(tls) {
		tls.release()
	}
	w.free_buffers()
}

// free_buffers releases the lane's idle buffers and scratch. It is safe to call
// again and runs after the worker loop has stopped.
fn (mut w Worker) free_buffers() {
	w.read_pool.clear()
	w.out_pool.clear()
	if !isnil(w.scratch) {
		w.scratch.free()
		vheap.release_ptr(w.scratch)
		w.scratch = unsafe { nil }
	}
}

// new_worker creates a worker with its own loop.
fn new_worker(srv &Server) !&Worker {
	return new_worker_on(srv, unsafe { &hub.Hub(nil) })
}

// new_worker_on creates a worker on `loop`. A nil loop makes the worker own and
// run a loop of its own; a loop from the application's pool is run by the
// application and shared with WebSocket connections.
fn new_worker_on(srv &Server, loop &hub.Hub) !&Worker {
	// The worker and its loop callbacks are GC roots for the pooled LoopConns, so
	// they live on the ordinary heap.
	mut w := &Worker{
		srv:       srv
		conns:     map[u64]&LoopConn{}
		scratch:   kit.new_worker(body_buffer_max: srv.body_buffer_max)
		read_pool: new_byte_pool()
		out_pool:  new_byte_pool()
	}
	if isnil(loop) {
		w.loop = hub.new(hub.HubOpts{
			user_data: voidptr(w)
		}) or {
			vheap.release_ptr(w)
			return err
		}
		w.owned_loop = true
	} else {
		w.loop = loop
		w.owned_loop = false
	}
	if srv.opts.tls_cert != '' {
		w.tls = new_tls_config(srv.opts.tls_cert, srv.opts.tls_key) or {
			if w.owned_loop {
				w.loop.close()
			}
			vheap.release_ptr(w)
			return err
		}
	}
	// The loop hands its transport state back to every callback, because a
	// callback receives the loop and an id and nothing else. The transport hook
	// releases the detached connection view after the hub closes its descriptor.
	raw_state := w.loop.transport_data()
	mut state := unsafe { &LoopState(nil) }
	if isnil(raw_state) {
		state = &LoopState{}
		w.loop.set_transport(voidptr(state), release_viper_conn)
	} else {
		state = unsafe { &LoopState(raw_state) }
	}
	if state.workers.len >= int(viper_slot_limit) {
		if w.owned_loop {
			w.loop.close()
		}
		w.free_tls()
		vheap.release_ptr(w)
		return error('${err_prefix}too many listeners on one loop')
	}
	w.state = state
	w.listener_id = viper_id_bit | (u64(state.workers.len) << viper_slot_shift)
	state.workers << w
	$if !linux {
		w.wake_attach = fn [w] (mut h hub.Hub) {
			w.drain_incoming(mut h)
		}
	}
	return w
}

// enqueue_conn hands an accepted descriptor to the loop thread on a platform
// that uses the fallback accept loop. The persistent wake closure drains the
// whole queue, so accepting a connection creates no closure and allocates only
// the queue slot.
fn (mut w Worker) enqueue_conn(fd int, ip_buf [64]u8, ip_len int) {
	w.incoming_lock.lock()
	vheap.grow(mut w.incoming, w.incoming.len + 1)
	w.incoming << Incoming{
		fd:     fd
		ip:     ip_buf
		ip_len: ip_len
	}
	w.incoming_lock.unlock()
	w.loop.post(w.wake_attach)
}

// drain_incoming attaches every connection the fallback accept loop queued for
// this worker.
fn (mut w Worker) drain_incoming(mut h hub.Hub) {
	for {
		w.incoming_lock.lock()
		if w.incoming_off >= w.incoming.len {
			w.incoming.clear()
			w.incoming_off = 0
			w.incoming_lock.unlock()
			break
		}
		inc := w.incoming[w.incoming_off]
		w.incoming_off++
		w.incoming_lock.unlock()
		w.attach_fd(mut h, inc.fd, inc.ip, inc.ip_len) or {}
	}
}

// set_conn and del_conn keep the connection map storage on the ordinary heap so
// the GC traces the LoopConn values it holds.
fn (mut w Worker) set_conn(c &LoopConn) {
	w.conns[c.id] = c
}

fn (mut w Worker) del_conn(id u64) {
	w.conns.delete(id)
}

// worker_of returns the worker whose slot is encoded in `id`.
fn worker_of(h &hub.Hub, id u64) ?&Worker {
	raw := h.transport_data()
	if isnil(raw) {
		return none
	}
	state := unsafe { &LoopState(raw) }
	slot := int((id & viper_slot_mask) >> viper_slot_shift)
	if slot < 0 || slot >= state.workers.len {
		return none
	}
	return state.workers[slot]
}

// worker_on_read is the read callback of every connection this package watches.
// The hub takes a plain function, so the state it needs comes back through the
// loop's transport data.
fn worker_on_read(mut h hub.Hub, id u64) {
	w := worker_of(h, id) or { return }
	w.on_read(mut h, id)
}

// worker_on_write finishes a response the socket did not take at once.
fn worker_on_write(mut h hub.Hub, id u64) {
	w := worker_of(h, id) or { return }
	w.on_write(mut h, id)
}

// worker_on_timeout closes a connection whose peer stopped sending.
fn worker_on_timeout(mut h hub.Hub, id u64) {
	w := worker_of(h, id) or { return }
	w.on_timeout(mut h, id)
}

// worker_on_listener accepts a batch of connections on the worker's own loop.
fn worker_on_listener(mut h hub.Hub, id u64) {
	if id & viper_conn_mask != 0 {
		return
	}
	w := worker_of(h, id) or { return }
	w.on_listener(mut h)
}

// worker_on_listener_retry re-arms a listener that was paused after a failed
// accept. The backoff is a timer on the loop, never a sleep on its thread.
fn worker_on_listener_retry(mut h hub.Hub, id u64) {
	if id & viper_conn_mask != 0 {
		return
	}
	w := worker_of(h, id) or { return }
	w.on_listener_retry(mut h)
}

// run drives the loop until the worker is told to stop.
fn (mut w Worker) run() {
	w.loop.run() or { eprintln('${err_prefix}worker loop: ${err.msg()}') }
	stdatomic.store_u64(&w.stopped, 1)
}

// reset_tcp_conn points a `net` connection object at a freshly accepted
// descriptor. The loop reuses the object across connections, so every field the
// `net` methods consult is reset to the accepted-connection state.
fn reset_tcp_conn(mut conn &net.TcpConn, fd int) {
	unsafe {
		*conn = net.TcpConn{
			sock:          net.tcp_socket_from_handle_raw(fd)
			handle:        fd
			read_timeout:  net.tcp_default_read_timeout
			write_timeout: net.tcp_default_write_timeout
			is_blocking:   false
		}
	}
}

// new_tcp_conn wraps an accepted descriptor in the `net` connection a handler
// sees if it takes the connection. The descriptor is already non-blocking and
// configured by the accept call, so no socket option syscall runs here.
fn new_tcp_conn(fd int) &net.TcpConn {
	mut conn := &net.TcpConn{}
	reset_tcp_conn(mut conn, fd)
	return conn
}

// refuse_fd answers a connection over the transport's limit and releases it.
// The refusal is best effort and never waits: accept runs on the loop thread, so
// a peer that does not read its 503 must not hold the loop in a write wait. A
// TLS listener cannot answer in plaintext: the bytes would corrupt the client's
// handshake, so it closes the connection instead.
fn refuse_fd(fd int, opts Options) {
	if opts.tls_cert == '' {
		mut out := []u8{cap: opts.write_buffer}
		mut date := kit.DateCache{}
		write_error(mut out, vix.fail(
			status:  503
			code:    'too_many_connections'
			message: 'the server is at its connection limit'
		), date.refresh())
		write_all(fd, out)
	}
	close_fd(fd)
}

// on_listener accepts up to accept_batch connections from this worker's
// listener. The listener is non-blocking, so EAGAIN is the normal end of a
// batch. A transient error pauses the watch and arms a timer with the growing
// backoff instead of spinning the loop.
fn (mut w Worker) on_listener(mut h hub.Hub) {
	if w.listener_fd < 0 {
		return
	}
	if stdatomic.load_u64(&w.srv.stopping) != 0 {
		w.close_listener(mut h)
		return
	}
	for _ in 0 .. accept_batch {
		mut ip_buf := [64]u8{}
		mut ip_len := 0
		fd := accept_fd(w.listener_fd, &ip_buf[0], 64, &ip_len)
		if fd < 0 {
			code := C.errno
			if code == C.EINTR {
				continue
			}
			if code == C.EAGAIN || code == C.EWOULDBLOCK {
				w.accept_backoff = 0
				return
			}
			w.accept_backoff = next_accept_backoff(w.accept_backoff)
			w.pause_listener(mut h)
			return
		}
		w.accept_backoff = 0
		if !w.srv.reserve_conn() {
			refuse_fd(fd, w.srv.opts)
			continue
		}
		w.attach_fd(mut h, fd, ip_buf, ip_len) or {}
	}
}

// pause_listener removes the listener's read interest and schedules a retry
// after the current backoff. The timer reuses the listener's registration id,
// which is not a connection id.
fn (mut w Worker) pause_listener(mut h hub.Hub) {
	if w.listener_paused {
		return
	}
	w.listener_paused = true
	h.set_interest(w.listener_id, false, false) or {}
	h.add_timer(w.listener_id, h.now() + hub.duration_ns(w.accept_backoff), worker_on_listener_retry)
}

// on_listener_retry re-arms the listener and tries again; another transient
// failure pauses it again with the next backoff.
fn (mut w Worker) on_listener_retry(mut h hub.Hub) {
	w.listener_paused = false
	h.set_interest(w.listener_id, true, false) or {
		w.pause_listener(mut h)
		return
	}
	w.on_listener(mut h)
}

// close_listener closes this worker's listener from the loop thread, or from the
// server thread while the loop has not started. Unwatching first keeps the
// backend from referring to a closed descriptor.
fn (mut w Worker) close_listener(mut h hub.Hub) {
	if w.listener_fd < 0 {
		return
	}
	h.remove_timer(w.listener_id)
	if w.listener_registered {
		h.unwatch(w.listener_id) or {}
		w.listener_registered = false
	}
	fd := w.listener_fd
	w.listener_fd = -1
	w.listener_paused = false
	close_fd(fd)
}

// attach_fd registers an accepted descriptor with this worker's loop and arms
// the idle timer. It runs on the loop thread as part of accepting or draining
// the fallback queue. A recycled connection keeps its `net` object, so ordinary
// connection churn does not allocate one per connection; a connection a handler
// detached leaves the pool with that object and the next attach allocates a
// fresh one.
fn (mut w Worker) attach_fd(mut h hub.Hub, fd int, ip_buf [64]u8, ip_len int) ! {
	mut c := if w.free.len > 0 { w.free.pop() } else { w.new_conn() }
	mut conn := c.conn
	if isnil(conn) {
		conn = new_tcp_conn(fd)
		c.conn = conn
	} else {
		reset_tcp_conn(mut conn, fd)
	}
	c.id = w.listener_id | w.next_id
	w.next_id++
	c.fd = fd
	c.last = h.now()
	c.tls = unsafe { nil }
	if !isnil(w.tls) {
		tls := new_tls_conn(w.tls, fd, w.srv.opts.read_buffer) or {
			conn.close() or {}
			w.recycle(mut c)
			w.srv.release_conn()
			return err
		}
		c.tls = tls
	}
	c.st.raw.loop = voidptr(w.loop)
	c.st.raw.scratch = &w.scratch_store
	c.remote_len = if ip_len > c.remote_buf.len { c.remote_buf.len } else { ip_len }
	for i in 0 .. c.remote_len {
		c.remote_buf[i] = ip_buf[i]
	}
	if c.remote_len > 0 {
		c.st.raw.remote_addr = unsafe {
			(&u8(&c.remote_buf[0])).vstring_with_len(c.remote_len)
		}
	} else {
		c.st.raw.remote_addr = ''
	}
	if isnil(c.vconn) {
		c.vconn = new_viper_conn()
	}
	c.vconn.conn = conn
	c.vconn.tls = c.tls
	c.vconn.tls_owned = false
	c.vconn.fd = fd
	c.vconn.active = 0
	c.vconn.closed = false
	c.vconn.released = 0
	stdatomic.store_u64(&c.vconn.closing, 0)
	stdatomic.store_u64(&c.vconn.tls_live, if isnil(c.tls) { 0 } else { 1 })
	c.st.raw.conn = vix.Conn(c.vconn)
	w.set_conn(c)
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
	timeout := if !isnil(c.tls) && c.tls.handshaking {
		w.srv.opts.header_timeout
	} else {
		w.srv.opts.idle_timeout
	}
	h.add_timer(c.id, c.last + hub.duration_ns(timeout), worker_on_timeout)
}

// new_conn allocates a connection object. Its read and output buffers are leased
// from the worker lane only while it has data to read or an answer to write, and
// returned when it becomes idle.
fn (mut w Worker) new_conn() &LoopConn {
	w.made++
	mut c := &LoopConn{}
	c.scan = new_head_scan()
	return c
}

// acquire_read lends a read buffer to the connection if it has none.
fn (mut w Worker) acquire_read(mut c LoopConn) {
	if c.read_held {
		return
	}
	c.read = w.read_pool.acquire(w.srv.opts.read_buffer, w.srv.opts.read_buffer)
	c.read_held = true
}

// release_read returns the connection's read buffer to the lane pool.
fn (mut w Worker) release_read(mut c LoopConn) {
	if !c.read_held {
		return
	}
	keep_max := if w.srv.opts.read_buffer > read_pool_keep_cap {
		w.srv.opts.read_buffer
	} else {
		read_pool_keep_cap
	}
	w.read_pool.release(mut c.read, keep_max)
	c.read_held = false
}

// release_read_if_idle releases the read buffer once no partial request uses it.
fn (mut w Worker) release_read_if_idle(mut c LoopConn) {
	if !c.read_held || c.filled != 0 || c.head_done || c.chunk_ready {
		return
	}
	clear_raw_views(mut c.st.raw)
	w.release_read(mut c)
}

// acquire_out lends an output buffer to the connection if it has none.
fn (mut w Worker) acquire_out(mut c LoopConn) {
	if c.out_held {
		return
	}
	c.out = w.out_pool.acquire(0, 0)
	c.out_held = true
	c.sent = 0
}

// release_out returns the connection's output buffer to the lane pool.
fn (mut w Worker) release_out(mut c LoopConn) {
	if !c.out_held {
		return
	}
	w.out_pool.release(mut c.out, w.srv.opts.write_buffer * 4)
	c.out_held = false
	c.sent = 0
}

// clear_raw_views drops slices the parser borrowed from the read buffer, so an
// idle connection does not keep a returned buffer alive. `remote_addr` is not a
// read-buffer view: it points into the connection's inline buffer and stays valid
// across keep-alive requests until `recycle` clears it.
fn clear_raw_views(mut raw vix.RawRequest) {
	raw.method = []u8{}
	raw.path = []u8{}
	raw.query = []u8{}
	raw.headers = []u8{}
	raw.source = vix.Buffered{}
}

// on_read takes what the peer sent and answers every complete request in it.
fn (mut w Worker) on_read(mut h hub.Hub, id u64) {
	mut c := w.conns[id] or { return }
	if c.closing {
		w.finish(mut h, mut c)
		return
	}
	if !isnil(c.tls) {
		w.on_read_tls(mut h, mut c)
		return
	}
	w.acquire_read(mut c)
	mut space := c.read.len - c.filled
	if space == 0 {
		// The buffer is full. It grows while the stage the request reached still
		// fits the limits, and the status the stage names is the answer once it
		// cannot: a head over the header ceiling is a 431, a body over the body
		// ceiling is a 413.
		if !w.grow(mut c) {
			w.date.refresh()
			w.refuse(mut h, mut c)
			return
		}
		space = c.read.len - c.filled
	}
	n := int(C.recv(c.fd, unsafe { &u8(c.read.data) + c.filled }, uint(space), 0))
	if n <= 0 {
		if n < 0 {
			code := C.errno
			if code == C.EINTR || code == C.EAGAIN || code == C.EWOULDBLOCK {
				w.release_read_if_idle(mut c)
				return
			}
		}
		w.finish(mut h, mut c)
		return
	}
	c.filled += n
	c.last = h.now()
	w.serve(mut h, mut c)
	if c.id !in w.conns {
		return
	}
	w.release_read_if_idle(mut c)
}

// grow grows the read buffer while the request in it may still fit within the
// limits. It reports whether the buffer grew, which is false once it reached the
// ceiling the stage of the request allows. Once the head is parsed and a
// Content-Length body is expected, it grows straight to the body end instead of
// doubling through every power of two; chunked and header stages keep doubling.
// A grown buffer stays in the lane pool up to `read_pool_keep_cap` when the
// connection becomes idle.
fn (mut w Worker) grow(mut c LoopConn) bool {
	w.acquire_read(mut c)
	ceiling := if c.head_done {
		c.scan.body_at + int(w.srv.limits.max_body_size)
	} else {
		int(w.srv.limits.max_header_size) + max_request_line_size + 2
	}
	if c.read.len >= ceiling {
		return false
	}
	mut next := c.read.len * 2
	if c.head_done && !c.scan.chunked && c.scan.length > 0 {
		need64 := i64(c.scan.body_at) + c.scan.length
		mut need := if need64 > i64(ceiling) { ceiling } else { int(need64) }
		// Jump straight to the body end only up to the keep cap. A slow client
		// that declares a huge body and then stops sending must not pin that
		// capacity on a half-read connection; larger bodies double from here.
		direct_cap := if w.srv.opts.read_buffer > read_pool_keep_cap {
			w.srv.opts.read_buffer
		} else {
			read_pool_keep_cap
		}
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
		return false
	}
	c.read.ensure_cap(next)
	unsafe {
		c.read.len = next
	}
	return true
}

// tls_handshake_step drives one handshake step. It returns 1 when the
// handshake is done, 0 while waiting for the socket, and -1 when the connection
// failed and was finished.
fn (mut w Worker) tls_handshake_step(mut h hub.Hub, mut c LoopConn) int {
	c.tls.readable()
	match c.tls.handshake_step() {
		.done {
			// The idle timer starts when the handshake ends, not when the socket
			// was accepted: a slow handshake is bounded by header_timeout.
			now := h.now()
			c.last = now
			h.add_timer(c.id, now + hub.duration_ns(w.srv.opts.idle_timeout), worker_on_timeout)
			return 1
		}
		.want_read, .want_write {
			w.set_tls_interest(mut h, mut c)
			return 0
		}
		.failed {
			w.finish(mut h, mut c)
			return -1
		}
	}
}

// set_tls_interest arms the read direction while the connection is open and
// the write direction when the session or the output needs it.
fn (mut w Worker) set_tls_interest(mut h hub.Hub, mut c LoopConn) {
	if isnil(c.tls) {
		return
	}
	write := c.tls.want_write || c.sent < c.out.len
	h.set_interest(c.id, !c.closing, write) or { w.finish(mut h, mut c) }
}

// on_read_tls handles readable events for a TLS connection: first the
// handshake, then decrypted plaintext drained into the request buffer.
fn (mut w Worker) on_read_tls(mut h hub.Hub, mut c LoopConn) {
	if c.tls.handshaking {
		step := w.tls_handshake_step(mut h, mut c)
		if step < 0 {
			return
		}
		if step == 0 {
			return
		}
		c.last = h.now()
	}
	for {
		if c.closing {
			w.finish(mut h, mut c)
			return
		}
		w.acquire_read(mut c)
		if c.filled >= c.read.len {
			if !w.grow(mut c) {
				w.date.refresh()
				w.refuse(mut h, mut c)
				return
			}
		}
		avail := c.read.len - c.filled
		res := c.tls.read_into(unsafe { &u8(c.read.data) + c.filled }, avail)
		match res.status {
			.ok {
				c.filled += res.n
				now := h.now()
				c.last = now
				w.serve(mut h, mut c)
				if c.id !in w.conns {
					return
				}
				if c.closing {
					w.finish(mut h, mut c)
					return
				}
				w.release_read_if_idle(mut c)
				if c.sent < c.out.len {
					if !w.flush(mut h, mut c) {
						return
					}
					if c.id !in w.conns {
						return
					}
				}
				if !c.tls.has_pending() {
					break
				}
			}
			.want_read {
				break
			}
			.want_write {
				w.set_tls_interest(mut h, mut c)
				return
			}
			.eof, .failed {
				w.finish(mut h, mut c)
				return
			}
		}
	}
	w.release_read_if_idle(mut c)
	w.set_tls_interest(mut h, mut c)
}

// on_write_tls flushes the session and then drives a pending read, because a
// mbedTLS write may need read and a read may need write (KeyUpdate control).
fn (mut w Worker) on_write_tls(mut h hub.Hub, mut c LoopConn) {
	if !w.flush_tls(mut h, mut c) {
		return
	}
	if c.id !in w.conns {
		return
	}
	if c.closing {
		w.finish(mut h, mut c)
		return
	}
	w.on_read_tls(mut h, mut c)
}

// on_write finishes a response the socket could not take at once and then
// answers whatever the peer pipelined behind it.
fn (mut w Worker) on_write(mut h hub.Hub, id u64) {
	mut c := w.conns[id] or { return }
	if !isnil(c.tls) {
		w.on_write_tls(mut h, mut c)
		return
	}
	if !w.flush(mut h, mut c) {
		return
	}
	if c.closing {
		w.finish(mut h, mut c)
		return
	}
	if c.filled > 0 {
		w.serve(mut h, mut c)
		if c.id in w.conns {
			w.release_read_if_idle(mut c)
		}
	}
}

// on_timeout closes a connection whose peer stopped sending. The timer is
// cancelled when the connection finishes; if it fires after the peer was read
// again, it re-arms itself for the connection's current deadline.
fn (mut w Worker) on_timeout(mut h hub.Hub, id u64) {
	mut c := w.conns[id] or { return }
	timeout := if !isnil(c.tls) && c.tls.handshaking {
		w.srv.opts.header_timeout
	} else if c.filled > 0 {
		w.srv.opts.header_timeout
	} else {
		w.srv.opts.idle_timeout
	}
	deadline := c.last + hub.duration_ns(timeout)
	if h.now() < deadline {
		h.add_timer(id, deadline, worker_on_timeout)
		return
	}
	w.finish(mut h, mut c)
}

// serve parses and answers the requests in the buffer, and stops when the buffer
// holds only part of one or when the output is already backed up.
fn (mut w Worker) serve(mut h hub.Hub, mut c LoopConn) {
	w.date.refresh()
	// One clock reading per event, shared by every request in the buffer, and only
	// when the application set a deadline: with no `request_timeout` the core never
	// reads the clock, so neither does the transport.
	c.st.raw.now = if w.srv.limits.request_timeout > 0 { time.sys_mono_now() } else { 0 }
	for {
		mut throttled := false
		for {
			code := c.scan.feed(c.read[..c.filled], mut c.st.raw, w.srv.limits)
			if code < 0 {
				w.fail(mut h, mut c, code)
				return
			}
			if code != head_complete {
				break
			}
			// The head is parsed, so what the buffer holds from here is a body: the
			// buffer may grow to the body ceiling and a request that cannot fit is a 413
			// and not a 431.
			c.head_done = true
			if c.scan.expect_continue && !c.continue_sent {
				c.continue_sent = true
				over_limit := !c.scan.chunked && c.scan.length > w.srv.limits.max_body_size
				complete := !c.scan.chunked && i64(c.filled - c.scan.body_at) >= c.scan.length
				if !over_limit && !complete {
					w.acquire_out(mut c)
					vbytes.push_string(mut c.out, 'HTTP/1.1 100 Continue\r\n\r\n')
				}
			}
			mut body_end := c.scan.body_at
			mut consumed := c.scan.body_at
			if c.scan.chunked {
				if !c.chunk_ready {
					c.chunk = new_chunked_after_head(c.scan.body_at, c.scan.count,
						c.st.raw.headers.len)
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
				// The limit is checked against the declared length, so a body over it is
				// refused before a byte of it is read.
				if c.scan.length > w.srv.limits.max_body_size {
					w.refuse(mut h, mut c)
					return
				}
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
			w.scratch.seed(mut c.ctx)
			w.srv.app.serve_into(mut c.ctx, &c.st.raw)
			w.scratch.store(&c.ctx)
			mode := c.ctx.resp.takeover_mode()
			if mode != .none {
				// The handler owns the descriptor: the transport writes no response, and
				// only a takeover closes it.
				c.ctx.clear_after_response()
				w.take(mut h, mut c, mode == .takeover)
				return
			}
			// The client is told the connection ends here, so a proxy in front of it
			// does not keep a socket the transport is about to close.
			close_after := c.scan.close
			if close_after && !kit.has_header(c.ctx.resp.headers, 'connection') {
				c.ctx.resp.headers << 'Connection: close\r\n'.bytes()
			}
			match c.ctx.resp.body {
				vix.Text, vix.Bytes, vix.BytesView {
					w.write_in_memory_response(mut c, w.date.cached())
				}
				vix.File {
					if !w.file(mut h, mut c) {
						c.ctx.clear_after_response()
						return
					}
				}
				vix.Stream {
					// Capture the response shape before stream: a stream with a body takes
					// the connection and clears the context through recycle.
					with_body := !kit.bodyless(c.ctx.resp.status)
						&& !kit.is_head(c.st.raw.method)
					w.stream(mut h, mut c)
					if with_body {
						c.ctx.clear_after_response()
						return
					}
				}
			}
			c.ctx.clear_after_response()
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
			c.continue_sent = false
			if close_after {
				c.closing = true
				break
			}
			// A peer that pipelines without reading would grow the output without
			// bound, so the loop stops serving until the socket takes what it has.
			if c.out.len - c.sent > w.srv.opts.write_buffer * 4 {
				throttled = true
				break
			}
		}
		// A response that ends the connection is the last thing the peer reads, so the
		// descriptor closes as soon as the socket has taken it.
		if !w.flush(mut h, mut c) {
			return
		}
		if c.closing {
			w.finish(mut h, mut c)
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

// scatter_min_body is the smallest body written with scatter-gather instead of
// copied into the connection's output buffer. A socketpair measurement puts the
// copy+send/sendmsg crossover near 2 KiB on Linux and 8 KiB on macOS, so 4 KiB
// keeps the small-response path on one buffer while large bodies avoid the copy.
const scatter_min_body = 4096

// append_response_body copies a split response body into the connection's owned
// output buffer. It is the fallback when a scatter-gather or TLS write did not
// take the whole response, so the borrowed view never survives the request.
fn append_response_body(mut out []u8, body kit.ResponseBody) {
	if !body.with_body || body.len <= 0 {
		return
	}
	out.ensure_cap(out.len + body.len)
	at := unsafe { kit.put_raw(out, out.len, body.ptr, body.len) }
	unsafe {
		out.len = at
	}
}

// tls_write_all writes as much of `data` as the session takes and returns the
// byte count plus whether the whole slice went out.
fn (mut c LoopConn) tls_write_all(data &u8, len int) (int, bool) {
	mut sent := 0
	for sent < len {
		res := c.tls.write_from(unsafe { data + sent }, len - sent)
		match res.status {
			.ok {
				if res.n <= 0 {
					return sent, false
				}
				sent += res.n
			}
			else {
				return sent, false
			}
		}
	}
	return sent, true
}

// write_in_memory_response serializes an in-memory response. When no earlier
// output is queued, the head and body go out with one scatter-gather call (or
// through the TLS session directly) and the body is copied into the output buffer
// only when the write is partial or would block. The borrowed body is therefore
// always consumed before the request returns.
fn (mut w Worker) write_in_memory_response(mut c LoopConn, date string) {
	w.acquire_out(mut c)
	if c.out.len == 0 && c.sent == 0 {
		body := kit.write_response_head_dated(mut c.out, &c.ctx, c.st.raw.method, date)
		if !body.with_body || body.len <= 0 {
			return
		}
		if body.len < scatter_min_body {
			append_response_body(mut c.out, body)
			return
		}
		if !isnil(c.tls) && c.out.len + body.len <= tls_record_max {
			// A head and body that fit in one TLS record are cheaper to copy into
			// the output buffer than to seal as two records.
			append_response_body(mut c.out, body)
			return
		}
		if isnil(c.tls) {
			total := c.out.len + body.len
			sent := int(C.viper_send_parts(c.fd, c.out.data, uint(c.out.len), body.ptr, uint(body.len)))
			if sent > 0 && sent >= total {
				c.out.clear()
				c.sent = 0
				return
			}
			append_response_body(mut c.out, body)
			c.sent = if sent > 0 { sent } else { 0 }
			return
		}
		if !c.tls.handshaking {
			head_len := c.out.len
			sent_head, mut ok := c.tls_write_all(c.out.data, head_len)
			mut sent_body := 0
			if ok {
				sent_body, ok = c.tls_write_all(unsafe { &u8(body.ptr) }, body.len)
			}
			if ok && sent_head == head_len && sent_body == body.len {
				c.out.clear()
				c.sent = 0
				return
			}
			append_response_body(mut c.out, body)
			c.sent = sent_head + sent_body
			return
		}
		append_response_body(mut c.out, body)
		return
	}
	kit.write_response_dated(mut c.out, &c.ctx, c.st.raw.method, date)
}

// flush writes what the socket takes and re-arms the interest. It reports whether
// the output is empty, which is when the caller may serve the next request.
fn (mut w Worker) flush(mut h hub.Hub, mut c LoopConn) bool {
	if !isnil(c.tls) {
		return w.flush_tls(mut h, mut c)
	}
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
		w.release_out(mut c)
	}
	h.set_interest(c.id, !c.closing, !done) or { w.finish(mut h, mut c) }
	return done
}

// flush_tls writes queued plaintext through the session. It returns whether the
// output is empty; a handshake still waiting or a socket that needs the other
// direction returns false after arming the interest.
fn (mut w Worker) flush_tls(mut h hub.Hub, mut c LoopConn) bool {
	if c.tls.handshaking {
		step := w.tls_handshake_step(mut h, mut c)
		if step < 0 {
			return false
		}
		if step == 0 {
			return false
		}
		c.last = h.now()
	}
	for c.sent < c.out.len {
		res := c.tls.write_from(unsafe { &u8(c.out.data) + c.sent }, c.out.len - c.sent)
		match res.status {
			.ok {
				c.sent += res.n
			}
			.want_write, .want_read {
				w.set_tls_interest(mut h, mut c)
				return false
			}
			else {
				w.finish(mut h, mut c)
				return false
			}
		}
	}
	done := c.sent >= c.out.len
	if done {
		w.release_out(mut c)
	}
	w.set_tls_interest(mut h, mut c)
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

// error writes a transport answer and ends the connection after it. When the
// socket cannot take the answer at once, the closing flag leaves it in the
// output buffer and `on_write` flushes it before finishing the connection.
fn (mut w Worker) error(mut h hub.Hub, mut c LoopConn, err vix.HttpError) {
	w.acquire_out(mut c)
	write_error(mut c.out, err, w.date.cached())
	c.closing = true
	if w.flush(mut h, mut c) {
		w.finish(mut h, mut c)
	}
}

// free_loop_tls releases a TLS session still owned by the loop. A handler that
// closed the view before taking it left the session here to be freed once.
fn free_loop_tls(mut c LoopConn) {
	if isnil(c.tls) {
		return
	}
	tls := c.tls
	c.tls = unsafe { nil }
	if !isnil(c.vconn) && c.vconn.tls == tls {
		c.vconn.tls = unsafe { nil }
		stdatomic.store_u64(&c.vconn.tls_live, 0)
	}
	tls.close_notify()
	tls.free()
	vheap.release_ptr(tls)
}

// finish releases a connection: it leaves the loop, the socket closes, its
// buffers return to the lane pool and the object waits for the next connection.
fn (mut w Worker) finish(mut h hub.Hub, mut c LoopConn) {
	h.unwatch(c.id) or {}
	if c.id !in w.conns {
		return
	}
	w.del_conn(c.id)
	h.remove_timer(c.id)
	free_loop_tls(mut c)
	// A handler that closed the connection through the view already released the
	// `net` object, so the transport must not close it a second time and must not
	// keep the dangling pointer for reuse.
	if isnil(c.vconn) || !isnil(c.vconn.conn) {
		c.conn.close() or {}
	} else {
		c.conn = unsafe { nil }
	}
	w.recycle(mut c)
	w.srv.release_conn()
}

// recycle resets a connection object and returns it to the worker's free list.
// The connection view `vconn` is separate from the transport object so a
// detached connection keeps its own view while the parser buffers are reused.
// A closed `conn` stays on the object for reuse; a detached one was cleared by
// `take` before recycling.
fn (mut w Worker) recycle(mut c LoopConn) {
	w.release_read(mut c)
	w.release_out(mut c)
	c.ctx.clear_after_response()
	c.fd = 0
	c.tls = unsafe { nil }
	c.filled = 0
	c.scan = new_head_scan()
	c.chunk = Chunked{}
	c.chunk_ready = false
	c.head_done = false
	c.continue_sent = false
	c.closing = false
	clear_raw_views(mut c.st.raw)
	c.st.raw.conn = vix.Conn(unsafe { nil })
	c.st.raw.remote_addr = ''
	c.remote_len = 0
	if w.free.len >= max_free_conns {
		// `take` clears both handles before recycling; an ordinary finish keeps
		// them, and they are distinct allocations.
		if !isnil(c.vconn) {
			vheap.release_ptr(c.vconn)
		}
		if !isnil(c.conn) {
			vheap.release_ptr(c.conn)
		}
		vheap.release_ptr(c)
		return
	}
	vheap.grow(mut w.free, w.free.len + 1)
	w.free << c
}

// take hands a connection to the handler that claimed it. The transport object
// is recycled immediately; the detached connection keeps the separate
// `ViperConn` view that the handler already holds.
fn (mut w Worker) take(mut h hub.Hub, mut c LoopConn, close bool) {
	h.unwatch(c.id) or {}
	h.remove_timer(c.id)
	in_conns := c.id in w.conns
	if in_conns {
		w.del_conn(c.id)
	}
	// Move the session to the view that leaves the loop. A view the handler
	// already closed no longer needs it; the loop frees it here.
	if !isnil(c.vconn) && !c.vconn.closed && !isnil(c.tls) {
		c.vconn.tls = c.tls
		c.vconn.tls_owned = true
		stdatomic.store_u64(&c.vconn.tls_live, 1)
		c.tls = unsafe { nil }
	} else {
		free_loop_tls(mut c)
	}
	if close {
		if !isnil(c.vconn) {
			c.vconn.close() or {}
			vheap.release_ptr(c.vconn)
		} else {
			c.conn.close() or {}
			vheap.release_ptr(c.conn)
		}
	} else if !isnil(c.vconn) && c.vconn.closed {
		// The handler detached and closed the connection without handing it to
		// the hub, so no loop will release its view.
		vheap.release_ptr(c.vconn)
	}
	// The detached view owns the `net` object now, or it was closed above.
	c.conn = unsafe { nil }
	c.vconn = unsafe { nil }
	w.recycle(mut c)
	if in_conns {
		w.srv.release_conn()
	}
}

// stream answers a `Stream` body. The head and every chunk go straight to the
// socket, because the client is waiting for bytes and not for the end of the body.
// The producer writes from this thread, so the descriptor goes back to blocking for
// the duration: the loop cannot turn while the body is being produced, and a stream
// is a takeover of the connection in everything but name.
fn (mut w Worker) stream(mut h hub.Hub, mut c LoopConn) {
	produce := match c.ctx.resp.body {
		vix.Stream { c.ctx.resp.body.produce }
		else { vix.StreamProducer(unsafe { nil }) }
	}
	if isnil(produce) {
		w.error(mut h, mut c, vix.fail(
			status:  500
			code:    'no_stream'
			message: 'a stream response carries no producer'
		))
		return
	}
	with_body := !kit.bodyless(c.ctx.resp.status) && !kit.is_head(c.st.raw.method)
	head := kit.Head{
		status:       c.ctx.resp.status
		headers:      c.ctx.resp.headers
		content_type: kit.resolve_content_type(c.ctx.resp.headers, c.ctx.resp.content_type_or(c.ctx.resp.content_type),
			'application/octet-stream')
		date:         w.date.cached()
		chunked:      with_body
		close:        with_body
	}
	mut head_bytes := []u8{cap: 512}
	kit.write_head(mut head_bytes, head)
	w.acquire_out(mut c)
	if !with_body {
		// A HEAD and a bodyless status end at the empty line, so the connection
		// stays with the loop and no producer runs.
		c.out << head_bytes
		if w.flush(mut h, mut c) && c.closing {
			w.finish(mut h, mut c)
		}
		return
	}
	if !isnil(c.tls) {
		// A TLS stream cannot go back to a blocking descriptor: the session is
		// driven through the same non-blocking writes, polling between them.
		timeout := net.tcp_default_write_timeout
		if !c.tls.write_all_blocking(c.out[c.sent..], timeout)
			|| !c.tls.write_all_blocking(head_bytes, timeout) {
			w.take(mut h, mut c, true)
			return
		}
		mut tls_writer := StreamWriter{
			fd:      c.fd
			tls:     c.tls
			timeout: timeout
			buf:     []u8{cap: 1024}
		}
		if produce_guarded(mut tls_writer, produce) {
			c.tls.write_all_blocking(stream_terminator.bytes(), timeout)
		}
		w.take(mut h, mut c, true)
		return
	}
	net.set_blocking(c.fd, true) or {}
	// Whatever an earlier pipelined response left unsent goes first, so the stream
	// does not overtake it.
	if !write_all(c.fd, c.out[c.sent..]) || !write_all(c.fd, head_bytes) {
		w.take(mut h, mut c, true)
		return
	}
	mut writer := StreamWriter{
		fd:  c.fd
		buf: []u8{cap: 1024}
	}
	if produce_guarded(mut writer, produce) {
		write_all(c.fd, stream_terminator.bytes())
	}
	w.take(mut h, mut c, true)
}

// close_all ends every connection this worker serves, closes its listener and
// stops an owned loop. It runs on the loop thread, so no request is ever in
// flight when it is called: a handler that was running when the shutdown was
// posted has already answered. A shared loop is stopped by the application after
// every server has drained, so one server does not stop it under another.
fn (mut w Worker) close_all(mut h hub.Hub) {
	w.close_listener(mut h)
	ids := w.conns.keys()
	for id in ids {
		mut c := w.conns[id] or { continue }
		// A response the socket has not taken yet gets one last chance: the client
		// asked for it before the shutdown, and it costs one syscall.
		w.flush(mut h, mut c)
		w.finish(mut h, mut c)
	}
	if w.owned_loop {
		h.stop()
	}
	stdatomic.store_u64(&w.stopped, 1)
}
