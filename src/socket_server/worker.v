module socket_server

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
import vix.internal.heap as vheap

fn C.recv(fd i32, buf voidptr, len uint, flags i32) i32
fn C.send(fd i32, buf voidptr, len uint, flags i32) i32
fn C.vix_socket_server_send_parts(fd i32, head voidptr, head_len uint, body voidptr, body_len uint) i64
fn C.shutdown(fd i32, how i32) i32
fn C.vix_tls_poll(fd int, write int, timeout_ms int) int

// vix_socket_server_id_bit keeps the transport's registration ids out of the range the hub
// hands to its own clients. A shared loop keeps both kinds in one id map, so
// the two counters must never meet. The remaining bits carry the worker's slot
// on the loop and the connection number: the listener id has no connection
// number, and connections start at one. This keeps ids unique when several
// servers share one loop.
const vix_socket_server_id_bit = u64(1) << 63
const vix_socket_server_slot_shift = 43
const vix_socket_server_slot_limit = u64(1) << 20
const vix_socket_server_listener_bit = u64(1) << 42
const vix_socket_server_conn_mask = vix_socket_server_listener_bit - 1
const vix_socket_server_slot_mask = (vix_socket_server_slot_limit - 1) << vix_socket_server_slot_shift

// accept_batch is how many connections one listener event accepts before the
// loop turns to timers and the other descriptors, so a connection burst cannot
// starve them.
const accept_batch = 64

fn new_conn_view() &Conn {
	return &Conn{}
}

// max_free_conns caps the per-lane pool of finished connection objects. A small
// pool absorbs ordinary churn without an allocation per connection; a burst of
// thousands of short connections drops the excess objects instead of pinning
const max_free_conns = 256

// read_pool_keep_cap is the largest read buffer a lane keeps for reuse. It is
// deliberately larger than the initial read_buffer: a request body (the arena
// JSON corpus averages ~13 KiB, the 8gbit upload is 100 KiB) grows the buffer
// past 4 KiB, and dropping it on every request would allocate and copy the body
// again on the next one. The pool's 512 KiB byte budget still bounds what one
// lane can retain, and idle connections hold no buffer at all.
const read_pool_keep_cap = 128 * 1024

fn release_conn_view(conn hub.Conn) {
	mut c := conn
	if mut c is Conn {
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

// WorkerListener is one listening socket owned by a worker loop. On Linux TCP
// addresses get one SO_REUSEPORT listener per worker.
struct WorkerListener {
mut:
	fd         int = -1
	id         u64
	registered bool
	paused     bool
	backoff    time.Duration
}

// A Worker is one event loop and the connections it serves. The loop is the
// phase-9 hub, so a worker owns no backend and no timer heap of its own: it
// registers each accepted descriptor with its watch callbacks and reads the clock
// the hub already runs.
struct Worker {
mut:
	srv &Server
	// state is the transport state of the loop this worker serves, and base_id
	// is the worker's registration id prefix on that loop.
	state   &LoopState = unsafe { nil }
	base_id u64
	// tls is this worker's TLS configuration, nil when TLS is disabled. It is
	// created before the loop starts and freed after the loop stops, so the
	// handshake path owns the RNG and the certificate without a lock.
	tls &TlsContext = unsafe { nil }
	// loop is the hub this worker runs. Its callbacks run on this worker's thread,
	// so the maps below are touched by one thread at a time.
	loop &hub.Hub = unsafe { nil }
	// owned_loop is true when the worker created its own loop and runs it on a
	// thread it started; a shared pool loop is run by the application's hub thread.
	owned_loop bool
	// conns is every connection this worker serves, keyed by the registration id
	// the watch and the timers carry.
	conns map[u64]&Connection
	// free holds the connections that finished, so the next one that arrives reuses
	// the connection object instead of allocating one per request.
	free    []&Connection
	next_id u64 = 1
	// made counts the connection objects this worker allocated, so a test can see
	// that a later connection reused an earlier one.
	made    int
	stopped u64
	// listeners are the TCP listening sockets this worker accepts from on Linux,
	// where every worker has its own SO_REUSEPORT sockets. The slice is empty on
	// a platform whose accept loop hands connections to the workers through
	// `incoming`.
	listeners []WorkerListener
	// incoming is the fallback handoff for a platform whose SO_REUSEPORT does not
	// balance connections: the accept thread appends accepted descriptors and
	// posts one persistent wake closure, and the loop drains the queue. On Linux
	// the loops accept directly and this queue is never used.
	incoming_lock sync.Mutex
	incoming      []Incoming
	incoming_off  int
	wake_attach   fn (mut hub.Hub) = unsafe { nil }
	// proto_worker is the protocol's per-loop state, created by the factory.
	proto_worker voidptr
	// read_pool and out_pool lend byte buffers to connections while they are
	// active; idle connections hold none of them.
	read_pool BytePool
	out_pool  BytePool
}

struct Incoming {
	fd     int
	ip     [64]u8
	ip_len int
}

// Connection is one connection on a worker's loop: the bytes read but not yet
// parsed, the bytes written but not yet sent, the parse state and the request the
// parser fills. Everything it needs is here, so a finished connection is recycled
// Connection is one transport connection on a worker's loop: the bytes read but
// not yet parsed, the bytes written but not yet sent, the TLS session and the
// protocol state. Everything it needs is here, so a finished connection is
// recycled by resetting these fields and not by freeing them.
@[heap]
pub struct Connection {
pub mut:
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
	last    i64
	closing bool
	// remote_buf holds the accepted peer address inline, so the protocol exposes
	// `raw.remote_addr` as a view of the connection and not a heap string allocated
	// on every accept. 46 bytes covers an IPv6 literal with room to spare; a longer
	// value is truncated rather than allocated.
	remote_buf [46]u8
	remote_len int
	read_held  bool
	out_held   bool
	// vconn is the connection a handler may take, and it is a view of the one the
	// transport accepted: a connection that is never taken costs no allocation and
	// no copy of the socket.
	vconn &Conn = unsafe { nil }
	// tls is the session of a TLS connection; nil for plaintext. It is owned by
	// the loop until a handler takes or detaches the connection, then moved to
	// vconn.
	tls &TlsConn = unsafe { nil }
	// worker is the loop that owns this connection and proto is its protocol state.
	worker   &Worker = unsafe { nil }
	proto    Protocol
	finished bool
	// upgrader and upgrader_worker let a protocol hand the connection to another
	// protocol after an HTTP/1 upgrade without importing the target protocol.
	upgrader        ProtocolUpgrader = ProtocolUpgrader(unsafe { nil })
	upgrader_worker voidptr
}

struct Conn {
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

fn (mut c Conn) finalize_locked() {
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
fn (mut c Conn) end_io() {
	c.lock.lock()
	c.active--
	if c.active == 0 && stdatomic.load_u64(&c.closing) != 0 && !c.closed {
		c.finalize_locked()
	}
	c.lock.unlock()
}

fn (mut c Conn) read(mut buf []u8) !int {
	if !isnil(c.tls) {
		return c.read_tls(mut buf)
	}
	if isnil(c.conn) {
		return error('socket_server: connection is closed')
	}
	return c.conn.read(mut buf)
}

fn (mut c Conn) read_tls(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	c.lock.lock()
	if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
		c.lock.unlock()
		return error('socket_server: connection is closed')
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
			return error('socket_server: connection is closed')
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
					return error('socket_server: read timed out')
				}
				write := if res.status == .want_write { 1 } else { 0 }
				if C.vix_tls_poll(fd, write, ms) < 0 {
					return error('socket_server: connection is closed')
				}
				if deadline != 0 && time.sys_mono_now() >= deadline {
					return error('socket_server: read timed out')
				}
			}
			else {
				return error('socket_server: TLS read failed')
			}
		}
	}
}

fn (mut c Conn) write(data []u8) !int {
	if !isnil(c.tls) {
		return c.write_tls(data)
	}
	if isnil(c.conn) {
		return error('socket_server: connection is closed')
	}
	return c.conn.write(data)
}

fn (mut c Conn) write_tls(data []u8) !int {
	if data.len == 0 {
		return 0
	}
	c.lock.lock()
	if c.closed || stdatomic.load_u64(&c.closing) != 0 || isnil(c.tls) {
		c.lock.unlock()
		return error('socket_server: connection is closed')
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
			return error('socket_server: connection is closed')
		}
		res := c.tls.write_from(unsafe { &u8(data.data) + sent }, data.len - sent)
		fd := c.fd
		c.lock.unlock()
		match res.status {
			.ok {
				if res.n <= 0 {
					c.close() or {}
					return error('socket_server: TLS write failed')
				}
				sent += res.n
			}
			.want_write, .want_read {
				ms := tls_remaining_ms(deadline)
				if ms == -2 {
					c.close() or {}
					return error('socket_server: write timed out')
				}
				write := if res.status == .want_write { 1 } else { 0 }
				if C.vix_tls_poll(fd, write, ms) < 0 {
					c.close() or {}
					return error('socket_server: connection is closed')
				}
				if deadline != 0 && time.sys_mono_now() >= deadline {
					c.close() or {}
					return error('socket_server: write timed out')
				}
			}
			else {
				// A TLS write that failed may have a pending record inside mbedtls;
				// closing keeps a later write from reusing that state with new bytes.
				c.close() or {}
				return error('socket_server: TLS write failed')
			}
		}
	}
	return sent
}

fn (mut c Conn) close() ! {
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
fn (c &Conn) codec() hub.Codec {
	if stdatomic.load_u64(&c.tls_live) == 0 {
		return hub.Codec(unsafe { nil })
	}
	return hub.Codec(c)
}

// read_nonblock is the hub.Codec read step: it decrypts as much plaintext as the
// socket already has, without blocking the loop.
fn (mut c Conn) read_nonblock(mut buf []u8) hub.CodecResult {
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
fn (mut c Conn) write_nonblock(data []u8) hub.CodecResult {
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

fn (mut c Conn) has_pending() bool {
	c.lock.lock()
	if c.closed || isnil(c.tls) {
		c.lock.unlock()
		return false
	}
	pending := c.tls.has_pending()
	c.lock.unlock()
	return pending
}

fn (mut c Conn) want_read() bool {
	c.lock.lock()
	if c.closed || isnil(c.tls) {
		c.lock.unlock()
		return false
	}
	want := c.tls.want_read
	c.lock.unlock()
	return want
}

fn (mut c Conn) want_write() bool {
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
fn (c &Conn) fd() int {
	return c.fd
}

fn (mut c Conn) set_read_timeout(d time.Duration) {
	c.read_timeout = d
	if !isnil(c.conn) {
		c.conn.set_read_timeout(d)
	}
}

fn (mut c Conn) set_write_timeout(d time.Duration) {
	c.write_timeout = d
	if !isnil(c.conn) {
		c.conn.set_write_timeout(d)
	}
}

// release returns the heap handle after the hub has closed the descriptor.
fn (mut c Conn) release() {
	if !stdatomic.compare_and_swap_u64(&c.released, 0, 1) {
		return
	}
	c.close() or {}
	vheap.release_ptr(&c)
}

// StreamWriter frames each chunk a producer writes and pushes it to the socket at
// once, because a stream is only useful if the client sees the bytes before the
// body ends.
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
// acquire_out lends an output buffer to the connection.
pub fn (mut c Connection) acquire_out() {
	c.worker.acquire_out(mut c)
}

// release_out returns the connection's output buffer to the lane pool.
pub fn (mut c Connection) release_out() {
	c.worker.release_out(mut c)
}

// grow_read grows the read buffer to at least `next` bytes.
pub fn (mut c Connection) grow_read(next int) {
	c.worker.acquire_read(mut c)
	if next <= c.read.len {
		return
	}
	c.read.ensure_cap(next)
	unsafe {
		c.read.len = next
	}
}

// flush writes what the socket takes and re-arms the interest.
pub fn (mut c Connection) flush(mut h hub.Hub) bool {
	return c.worker.flush(mut h, mut c)
}

// finish releases the connection and closes its socket.
pub fn (mut c Connection) finish(mut h hub.Hub) {
	c.worker.finish(mut h, mut c)
}

// take hands the connection view to the handler and recycles the transport object.
pub fn (mut c Connection) take(mut h hub.Hub, close bool) {
	c.worker.take(mut h, mut c, close)
}

// loop_ptr returns the hub loop pointer the protocol stores in `RawRequest.loop`.
pub fn (c &Connection) loop_ptr() voidptr {
	return voidptr(c.worker.loop)
}

// remote_addr returns a view of the accepted peer address, or an empty string.
pub fn (c &Connection) remote_addr() string {
	if c.remote_len <= 0 {
		return ''
	}
	return unsafe { (&u8(&c.remote_buf[0])).vstring_with_len(c.remote_len) }
}

// conn_view returns the handler-facing connection view of this connection.
pub fn (mut c Connection) conn_view() vix.Conn {
	return vix.Conn(c.vconn)
}

// set_upgrader installs the protocol factory that may take this connection over
// after a protocol upgrade.
pub fn (mut c Connection) set_upgrader(upgrader ProtocolUpgrader, worker voidptr) {
	c.upgrader = upgrader
	c.upgrader_worker = worker
}

// has_upgrader reports whether a protocol factory can accept an upgrade.
pub fn (c &Connection) has_upgrader() bool {
	return c.upgrader != ProtocolUpgrader(unsafe { nil })
}

// upgrader_settings decodes an upgrade settings value through the installed
// upgrader.
pub fn (c &Connection) upgrader_settings(value string) ![]u8 {
	if c.upgrader == ProtocolUpgrader(unsafe { nil }) {
		return error('socket_server: no protocol upgrader is installed')
	}
	mut u := c.upgrader
	return u.upgrade_settings(value)
}

// upgrade_protocol replaces the current protocol with the one the upgrader
// builds for `req`, closes the old protocol state and drives the new protocol
// over the bytes already buffered.
pub fn (mut c Connection) upgrade_protocol(mut h hub.Hub, req UpgradeRequest) !bool {
	if c.upgrader == ProtocolUpgrader(unsafe { nil }) {
		return error('socket_server: no protocol upgrader is installed')
	}
	mut u := c.upgrader
	new_proto := u.upgrade_connection(c.upgrader_worker, mut c, req)!
	mut old := c.proto
	c.proto = new_proto
	if old != Protocol(unsafe { nil }) {
		old.on_close(mut c)
	}
	if c.filled > 0 {
		c.proto.on_data(mut c, mut h)!
	} else {
		c.proto.on_write(mut c, mut h)!
	}
	return true
}

// is_tls reports whether the connection carries a TLS session.
pub fn (c &Connection) is_tls() bool {
	return !isnil(c.tls)
}

// tls_handshaking reports whether the TLS handshake is still in progress.
pub fn (c &Connection) tls_handshaking() bool {
	return !isnil(c.tls) && c.tls.handshaking
}

// tls_record_fits reports whether a head and body of the given sizes fit in one
// TLS record.
pub fn (c &Connection) tls_record_fits(head_len int, body_len int) bool {
	return !isnil(c.tls) && head_len + body_len <= tls_record_max
}

// tls_write_raw writes through the non-blocking TLS session and returns the
// number of bytes accepted plus whether the whole slice went out.
pub fn (mut c Connection) tls_write_raw(data &u8, len int) (int, bool) {
	if isnil(c.tls) {
		return 0, false
	}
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

// send_parts_raw sends a head and a borrowed body with one scatter-gather call.
pub fn (mut c Connection) send_parts_raw(head &u8, head_len int, body voidptr, body_len int) int {
	return int(C.vix_socket_server_send_parts(c.fd, head, uint(head_len), body, uint(body_len)))
}

// write_all_blocking writes every byte through TLS or a blocking descriptor.
pub fn (mut c Connection) write_all_blocking(data []u8, timeout time.Duration) bool {
	if !isnil(c.tls) {
		return c.tls.write_all_blocking(data, timeout)
	}
	return write_all(c.fd, data)
}

// set_blocking toggles blocking mode on a plaintext descriptor; TLS stays
// non-blocking and is driven by polling.
pub fn (mut c Connection) set_blocking(on bool) {
	if isnil(c.tls) {
		net.set_blocking(c.fd, on) or {}
	}
}

// send_file sends a file body through TLS or the kernel copy primitive.
pub fn (mut c Connection) send_file(path string, start i64, length i64, timeout time.Duration) bool {
	if !isnil(c.tls) {
		if !isnil(c.worker) {
			mut w := c.worker
			mut buf := w.out_pool.acquire(file_chunk_size, file_chunk_size)
			defer {
				w.out_pool.release(mut buf, file_chunk_size)
			}
			return send_file_tls(mut c.tls, path, start, length, timeout, mut buf)
		}
		mut buf := []u8{len: file_chunk_size}
		return send_file_tls(mut c.tls, path, start, length, timeout, mut buf)
	}
	if !isnil(c.worker) {
		mut w := c.worker
		return send_file_pooled(c.fd, path, start, length, mut w.out_pool)
	}
	return send_file(c.fd, path, start, length)
}

// free_tls releases this worker's TLS configuration, protocol worker state and
// pooled memory after the loop stopped.
fn (mut w Worker) free_tls() {
	tls := w.tls
	w.tls = unsafe { nil }
	if !isnil(tls) {
		tls.release()
	}
	w.free_buffers()
}

// free_buffers releases the lane's idle buffers and protocol worker state. It is
// safe to call again and runs after the worker loop has stopped.
fn (mut w Worker) free_buffers() {
	w.read_pool.clear()
	w.out_pool.clear()
	if !isnil(w.proto_worker) {
		w.srv.factory.free_worker(w.proto_worker)
		w.proto_worker = unsafe { nil }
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
	// The worker and its loop callbacks are GC roots for the pooled Connections, so
	// they live on the ordinary heap.
	mut w := &Worker{
		srv:       srv
		conns:     map[u64]&Connection{}
		read_pool: new_byte_pool()
		out_pool:  new_byte_pool()
	}
	w.proto_worker = srv.factory.new_worker(srv.opts, srv.body_buffer_max)
	if isnil(loop) {
		w.loop = hub.new(hub.HubOpts{
			user_data: voidptr(w)
		}) or {
			srv.factory.free_worker(w.proto_worker)
			vheap.release_ptr(w)
			return err
		}
		w.owned_loop = true
	} else {
		w.loop = loop
		w.owned_loop = false
	}
	if srv.opts.tls.cert != '' {
		w.tls = new_tls_context(srv.opts.tls.cert, srv.opts.tls.key, srv.opts.tls.alpn) or {
			if w.owned_loop {
				w.loop.close()
			}
			srv.factory.free_worker(w.proto_worker)
			vheap.release_ptr(w)
			return err
		}
	}
	raw_state := w.loop.transport_data()
	mut state := unsafe { &LoopState(nil) }
	if isnil(raw_state) {
		state = &LoopState{}
		w.loop.set_transport(voidptr(state), release_conn_view)
	} else {
		state = unsafe { &LoopState(raw_state) }
	}
	if state.workers.len >= int(vix_socket_server_slot_limit) {
		if w.owned_loop {
			w.loop.close()
		}
		w.free_tls()
		vheap.release_ptr(w)
		return error('${err_prefix}too many listeners on one loop')
	}
	w.state = state
	w.base_id = vix_socket_server_id_bit | (u64(state.workers.len) << vix_socket_server_slot_shift)
	state.workers << w
	w.wake_attach = fn [w] (mut h hub.Hub) {
		w.drain_incoming(mut h)
	}
	return w
}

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
// the GC traces the Connection values it holds.
fn (mut w Worker) set_conn(c &Connection) {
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
	slot := int((id & vix_socket_server_slot_mask) >> vix_socket_server_slot_shift)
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
	if id & vix_socket_server_listener_bit == 0 {
		return
	}
	w := worker_of(h, id) or { return }
	w.on_listener(mut h, int(id & vix_socket_server_conn_mask))
}

// worker_on_listener_retry re-arms a listener that was paused after a failed
// accept. The backoff is a timer on the loop, never a sleep on its thread.
fn worker_on_listener_retry(mut h hub.Hub, id u64) {
	if id & vix_socket_server_listener_bit == 0 {
		return
	}
	w := worker_of(h, id) or { return }
	w.on_listener_retry(mut h, int(id & vix_socket_server_conn_mask))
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

fn (mut w Worker) on_listener(mut h hub.Hub, index int) {
	if index < 0 || index >= w.listeners.len {
		return
	}
	if stdatomic.load_u64(&w.srv.stopping) != 0 {
		w.close_listener(mut h, index)
		return
	}
	fd := w.listeners[index].fd
	if fd < 0 {
		return
	}
	for _ in 0 .. accept_batch {
		mut ip_buf := [64]u8{}
		mut ip_len := 0
		conn_fd := accept_fd(fd, &ip_buf[0], 64, &ip_len)
		if conn_fd < 0 {
			code := C.errno
			if code == C.EINTR {
				continue
			}
			if code == C.EAGAIN || code == C.EWOULDBLOCK {
				w.listeners[index].backoff = 0
				return
			}
			w.listeners[index].backoff = next_accept_backoff(w.listeners[index].backoff)
			w.pause_listener(mut h, index)
			return
		}
		w.listeners[index].backoff = 0
		if !w.srv.reserve_conn() {
			w.srv.factory.refuse(conn_fd, w.srv.opts)
			continue
		}
		w.attach_fd(mut h, conn_fd, ip_buf, ip_len) or {}
	}
}

// pause_listener removes the listener's read interest and schedules a retry
// after the current backoff. The timer reuses the listener's registration id,
// which is not a connection id.
fn (mut w Worker) pause_listener(mut h hub.Hub, index int) {
	if index < 0 || index >= w.listeners.len || w.listeners[index].paused {
		return
	}
	w.listeners[index].paused = true
	id := w.listeners[index].id
	h.set_interest(id, false, false) or {}
	h.add_timer(id, h.now() + hub.duration_ns(w.listeners[index].backoff), worker_on_listener_retry)
}

// on_listener_retry re-arms the listener and tries again; another transient
// failure pauses it again with the next backoff.
fn (mut w Worker) on_listener_retry(mut h hub.Hub, index int) {
	if index < 0 || index >= w.listeners.len {
		return
	}
	w.listeners[index].paused = false
	id := w.listeners[index].id
	h.set_interest(id, true, false) or {
		w.pause_listener(mut h, index)
		return
	}
	w.on_listener(mut h, index)
}

// close_listener closes one of this worker's listeners from the loop thread, or
// from the server thread while the loop has not started. Unwatching first keeps
// the backend from referring to a closed descriptor.
fn (mut w Worker) close_listener(mut h hub.Hub, index int) {
	if index < 0 || index >= w.listeners.len {
		return
	}
	if w.listeners[index].fd < 0 {
		return
	}
	id := w.listeners[index].id
	h.remove_timer(id)
	if w.listeners[index].registered {
		h.unwatch(id) or {}
		w.listeners[index].registered = false
	}
	fd := w.listeners[index].fd
	w.listeners[index].fd = -1
	w.listeners[index].paused = false
	close_fd(fd)
}

// close_listeners closes every listener this worker owns.
fn (mut w Worker) close_listeners(mut h hub.Hub) {
	for i in 0 .. w.listeners.len {
		w.close_listener(mut h, i)
	}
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
	c.id = w.base_id | w.next_id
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
	c.worker = w
	c.finished = false
	c.remote_len = if ip_len > c.remote_buf.len { c.remote_buf.len } else { ip_len }
	for i in 0 .. c.remote_len {
		c.remote_buf[i] = ip_buf[i]
	}
	if isnil(c.vconn) {
		c.vconn = new_conn_view()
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
	if isnil(c.tls) {
		c.proto = w.srv.factory.new_connection(w.proto_worker, mut c, '') or {
			conn.close() or {}
			w.recycle(mut c)
			w.srv.release_conn()
			return err
		}
	}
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

// negotiated_alpn returns the ALPN protocol selected by the TLS handshake, or an
// empty string for plaintext and for a client that offered no ALPN.
fn (c &Connection) negotiated_alpn() string {
	if isnil(c.tls) {
		return ''
	}
	return c.tls.negotiated_alpn()
}

// new_conn allocates a connection object. Its read and output buffers are leased
// from the worker lane only while it has data to read or an answer to write, and
// returned when it becomes idle.
fn (mut w Worker) new_conn() &Connection {
	w.made++
	mut c := &Connection{
		proto: Protocol(unsafe { nil })
	}
	c.worker = w
	return c
}

// acquire_read lends a read buffer to the connection if it has none.
fn (mut w Worker) acquire_read(mut c Connection) {
	if c.read_held {
		return
	}
	c.read = w.read_pool.acquire(w.srv.opts.read_buffer, w.srv.opts.read_buffer)
	c.read_held = true
}

// release_read returns the connection's read buffer to the lane pool.
fn (mut w Worker) release_read(mut c Connection) {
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

// release_read_if_idle releases the read buffer once the protocol says no partial
// request uses it.
fn (mut w Worker) release_read_if_idle(mut c Connection) {
	if !c.read_held || c.filled != 0 || isnil(c.proto) || !c.proto.is_read_idle() {
		return
	}
	c.proto.on_read_idle(mut c)
	w.release_read(mut c)
}

// acquire_out lends an output buffer to the connection if it has none.
fn (mut w Worker) acquire_out(mut c Connection) {
	if c.out_held {
		return
	}
	c.out = w.out_pool.acquire(0, 0)
	c.out_held = true
	c.sent = 0
}

// release_out returns the connection's output buffer to the lane pool.
fn (mut w Worker) release_out(mut c Connection) {
	if !c.out_held {
		return
	}
	w.out_pool.release(mut c.out, w.srv.opts.write_buffer * 4)
	c.out_held = false
	c.sent = 0
}

// on_read takes what the peer sent and answers every complete request in it.
// on_read takes what the peer sent and hands it to the protocol.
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
		if !c.proto.on_full(mut c, mut h) {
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
	c.proto.on_data(mut c, mut h) or {
		w.finish(mut h, mut c)
		return
	}
	if c.id !in w.conns {
		return
	}
	w.release_read_if_idle(mut c)
}

fn (mut w Worker) tls_handshake_step(mut h hub.Hub, mut c Connection) int {
	c.tls.readable()
	match c.tls.handshake_step() {
		.done {
			// The protocol is created after the handshake so a TLS listener can
			// select it from the negotiated ALPN protocol.
			if c.proto == Protocol(unsafe { nil }) {
				c.proto = w.srv.factory.new_connection(w.proto_worker, mut c, c.negotiated_alpn()) or {
					w.finish(mut h, mut c)
					return -1
				}
			}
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
fn (mut w Worker) set_tls_interest(mut h hub.Hub, mut c Connection) {
	if isnil(c.tls) {
		return
	}
	write := c.tls.want_write || c.sent < c.out.len
	h.set_interest(c.id, !c.closing, write) or { w.finish(mut h, mut c) }
}

// on_read_tls handles readable events for a TLS connection: first the
// handshake, then decrypted plaintext drained into the request buffer.
// on_read_tls handles readable events for a TLS connection: first the
// handshake, then decrypted plaintext drained into the request buffer.
fn (mut w Worker) on_read_tls(mut h hub.Hub, mut c Connection) {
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
			if !c.proto.on_full(mut c, mut h) {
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
				c.proto.on_data(mut c, mut h) or {
					w.finish(mut h, mut c)
					return
				}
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
fn (mut w Worker) on_write_tls(mut h hub.Hub, mut c Connection) {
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

// on_write finishes a response the socket could not take at once and then lets
// the protocol answer whatever the peer pipelined behind it.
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
		c.proto.on_write(mut c, mut h) or {
			w.finish(mut h, mut c)
			return
		}
		if c.id in w.conns {
			w.release_read_if_idle(mut c)
		}
	}
}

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
fn (mut w Worker) flush(mut h hub.Hub, mut c Connection) bool {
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
fn (mut w Worker) flush_tls(mut h hub.Hub, mut c Connection) bool {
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

// limits returns the application limits resolved for this server.
pub fn (c &Connection) limits() vix.Limits {
	return c.worker.srv.limits
}

// app returns the application served by this connection.
pub fn (c &Connection) app() &vix.App {
	return c.worker.srv.app
}

// opts returns the resolved transport options of this server.
pub fn (c &Connection) opts() Options {
	return c.worker.srv.opts
}

// read_keep_cap is the largest read buffer the lane pool retains.
pub fn (c &Connection) read_keep_cap() int {
	base := c.worker.srv.opts.read_buffer
	return if base > read_pool_keep_cap { base } else { read_pool_keep_cap }
}

// close_proto lets the protocol release its per-connection state and clears the
// interface so recycling does not call it twice.
fn close_proto(mut c Connection) {
	if c.proto != Protocol(unsafe { nil }) {
		c.proto.on_close(mut c)
		c.proto = Protocol(unsafe { nil })
	}
}

fn free_loop_tls(mut c Connection) {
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
fn (mut w Worker) finish(mut h hub.Hub, mut c Connection) {
	h.unwatch(c.id) or {}
	if c.id !in w.conns {
		return
	}
	c.finished = true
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
	close_proto(mut c)
	w.recycle(mut c)
	w.srv.release_conn()
}

// recycle resets a connection object and returns it to the worker's free list.
// The connection view `vconn` is separate from the transport object so a
// detached connection keeps its own view while the parser buffers are reused.
// A closed `conn` stays on the object for reuse; a detached one was cleared by
// `take` before recycling.
fn (mut w Worker) recycle(mut c Connection) {
	w.release_read(mut c)
	w.release_out(mut c)
	c.fd = 0
	c.tls = unsafe { nil }
	c.filled = 0
	c.closing = false
	c.remote_len = 0
	c.proto = Protocol(unsafe { nil })
	c.upgrader = ProtocolUpgrader(unsafe { nil })
	c.upgrader_worker = unsafe { nil }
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
// `Conn` view that the handler already holds.
fn (mut w Worker) take(mut h hub.Hub, mut c Connection, close bool) {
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
	close_proto(mut c)
	w.recycle(mut c)
	if in_conns {
		w.srv.release_conn()
	}
}

// close_all ends every connection this worker serves, closes its listener and
// stops an owned loop. It runs on the loop thread, so no request is ever in
// flight when it is called: a handler that was running when the shutdown was
// posted has already answered. A shared loop is stopped by the application after
// every server has drained, so one server does not stop it under another.
fn (mut w Worker) close_all(mut h hub.Hub) {
	w.close_listeners(mut h)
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

// ConnectionWake is a thread-safe handle that wakes the connection's loop and
// lets its protocol drain output produced by a request task. It carries the loop
// and the connection registration id, not a pointer to the connection, so a
// wake that arrives after the connection finished resolves nothing and returns.
pub struct ConnectionWake {
mut:
	loop &hub.Hub = unsafe { nil }
	id   u64
}

// wake_handle returns the handle a protocol task uses to wake this connection's
// loop.
pub fn (mut c Connection) wake_handle() ConnectionWake {
	return ConnectionWake{
		loop: c.worker.loop
		id:   c.id
	}
}

// wake posts one protocol flush to the connection's loop. It is safe to call
// from any thread and after the connection closed: the callback resolves the
// connection by id and does nothing when it is gone.
pub fn (w ConnectionWake) wake() {
	if isnil(w.loop) {
		return
	}
	loop := w.loop
	id := w.id
	loop.post(fn [id] (mut h hub.Hub) {
		mut worker := worker_of(h, id) or { return }
		if stdatomic.load_u64(&worker.stopped) != 0 {
			return
		}
		mut c := worker.conns[id] or { return }
		c.proto.on_write(mut c, mut h) or { worker.finish(mut h, mut c) }
	})
}
