module hub

#include <sys/socket.h>
#include <errno.h>

import sync
import sync.stdatomic
import time

fn C.recv(fd i32, buf voidptr, len uint, flags i32) i32
fn C.send(fd i32, buf voidptr, len uint, flags i32) i32
fn C.shutdown(fd i32, how i32) i32

// Connection limits. A zero value in HubOpts means the default below, so a hub
// built from the zero value is usable.
const hub_default_read_buffer = 3072
const hub_default_max_pending_bytes = 1 << 20
const hub_default_max_pending = 256
const hub_default_close_timeout = 5 * time.second

// hub_free_bufs bounds the read buffers kept for reuse, so a burst of closed
// connections cannot hold their memory for the life of the process.
const hub_free_bufs = 4096

// Conn is what the reactor needs from a connection: a descriptor it can watch and
// the adapter's own close. The hub reads and writes the descriptor itself with
// non-blocking calls, so the contract is deliberately smaller than `vix.Conn`:
// that interface is all-or-error and a reactor needs the partial count.
//
// An adapter bridges its takeover connection to this contract, which is how the
// close keeps the adapter's semantics (`fast.ConnWrap` shuts the socket down
// before it closes it). `test.MemoryConn` has no descriptor and does not
// implement it; the hub is a transport, not an in-memory stream.
pub interface Conn {
	// fd returns the descriptor the loop watches.
	fd() int
mut:
	// close releases the connection. The loop calls it on its own thread when
	// the connection ends.
	close() !
}

// CodecStatus is the result of one non-blocking codec operation.
pub enum CodecStatus {
	ok
	want_read
	want_write
	eof
	failed
}

// CodecResult is one codec step: a status and, for `ok`, the byte count.
pub struct CodecResult {
pub:
	status CodecStatus
	n      int
}

// Codec is the optional transport seam for a connection whose plaintext is not
// the socket's bytes, such as TLS. The hub calls it on its loop thread only;
// every method is non-blocking and reports partial counts explicitly.
pub interface Codec {
mut:
	// has_pending reports decrypted bytes already buffered without a socket read.
	has_pending() bool
	// want_read reports that the next step needs the socket readable.
	want_read() bool
	// want_write reports that the next step needs the socket writable.
	want_write() bool
	// read_nonblock reads plaintext without blocking.
	read_nonblock(mut buf []u8) CodecResult
	// write_nonblock writes plaintext without blocking.
	write_nonblock(data []u8) CodecResult
}

// CodecProvider is the optional seam an adapter's hub.Conn implements when the
// connection needs a codec. A plaintext connection returns a nil Codec and stays
// on the hub's raw socket path, so the check happens once at attach, never per
// event.
pub interface CodecProvider {
	// codec returns the connection's codec, or a nil interface for plaintext.
	codec() Codec
}

// ConnState is the lifecycle of a connection the hub owns. `open` writes and
// reads; `closing` has been asked to close and waits for its output to drain and
// the peer to close; `closed` is done and its descriptor is released.
enum ConnState {
	open
	closing
	closed
}

// Client is one connection the hub owns: a connection handle, a read buffer, a
// queue of output the loop has not written yet, and the state of the close. It is
// a handle, not a copy, and its methods are safe to call from another thread:
// `write` appends to the queue under a lock and wakes the loop, which does the
// writing.
//
// A client is valid until the connection is closed. The handler a connection is
// attached with stores its own state in `data`.
pub struct Client {
pub:
	// id is the registration identity of the connection. It is not the
	// descriptor, because a closed descriptor is reused by the next connection.
	id u64
pub mut:
	// data is the slot a handler keeps its own state in. The hub never reads or
	// writes it.
	data voidptr
mut:
	hub               &Hub = unsafe { nil }
	conn              Conn
	sock_fd           int
	codec             Codec
	has_codec         bool
	handler           Handler
	topics            []string
	state_raw         u64
	read_buf          []u8
	lock              sync.Mutex
	out               []u8
	out_off           int
	writes            []int
	writes_off        int
	ext_pending       u64
	ext_items         u64
	loop_out          []u8
	loop_out_off      int
	loop_writes       []int
	loop_writes_off   int
	loop_pending      u64
	loop_items        u64
	queued            bool
	loop_queued       bool
	shutdown_sent     bool
	shutdown_notified bool
	timer_armed       bool
	// interest_read and interest_write mirror the watch's directions, so a flush
	// that does not change them skips the id/fd map lookups and the backend call.
	interest_read  bool
	interest_write bool
}

// state reads the connection state atomically: the loop thread writes it in
// callbacks and flushes, while another thread may close or write concurrently.
fn (c &Client) state() ConnState {
	return unsafe { ConnState(int(stdatomic.load_u64(&c.state_raw))) }
}

fn (c &Client) set_state(state ConnState) {
	stdatomic.store_u64(&c.state_raw, u64(int(state)))
}

fn (c &Client) cas_state(from ConnState, to ConnState) bool {
	return stdatomic.compare_and_swap_u64(&c.state_raw, u64(int(from)), u64(int(to)))
}

// write appends a copy of `data` to the connection's output queue and wakes the
// loop, which writes what fits and re-arms the writable interest for the rest. It
// is safe to call from another thread. A connection that is closing or closed
// refuses the write, and so does one whose queued output would exceed
// `HubOpts.max_pending_bytes` or `HubOpts.max_pending`: that connection is
// closed rather than allowed to grow the process.
pub fn (mut c Client) write(data []u8) ! {
	if data.len == 0 {
		return
	}
	return c.enqueue(data)
}

// write_string appends `s` to the connection's output queue. It is `write` for a
// string, with the same limits and the same thread safety.
pub fn (mut c Client) write_string(s string) ! {
	if s == '' {
		return
	}
	return c.enqueue(unsafe { s.str.vbytes(s.len) })
}

// write_owned appends `data` to the connection's output queue. The bytes are
// copied into the connection's reusable buffer, so the caller keeps ownership of
// `data` and may reuse or change it after the call. It has the same limits and
// thread safety as `write`.
pub fn (mut c Client) write_owned(data []u8) ! {
	if data.len == 0 {
		return
	}
	return c.enqueue(data)
}

// write_loop appends `data` from a callback running on the connection's loop.
// It skips the wake pipe: the loop flushes the connection before returning from
// its turn. Calling it from another thread is a programming error.
pub fn (mut c Client) write_loop(data []u8) ! {
	if data.len == 0 {
		return
	}
	return c.write_loop_parts([]u8{}, data)
}

// write_loop_parts appends two byte slices from a callback running on the
// connection's loop as one queued write, without waking the loop. It lets a
// protocol write a frame header from a stack buffer and the payload in one
// copy.
pub fn (mut c Client) write_loop_parts(head []u8, payload []u8) ! {
	total := head.len + payload.len
	if total == 0 {
		return
	}
	state := c.state()
	if state != .open {
		return error('hub: write on a ${state.str()} connection')
	}
	opts := c.hub.opts
	// The loop thread owns loop_out/loop_writes, so their current lengths are
	// authoritative without an atomic load; only the external queue can change
	// from another thread.
	loop_pending := u64(c.loop_out.len - c.loop_out_off)
	loop_items := u64(c.loop_writes.len - c.loop_writes_off)
	pending := int(loop_pending + stdatomic.load_u64(&c.ext_pending))
	queued := int(loop_items + stdatomic.load_u64(&c.ext_items))
	if pending + total > opts.max_pending_bytes || queued >= opts.max_pending {
		if c.cas_state(.open, .closed) {
			c.hub.mark_loop_dirty(c.id)
		}
		return error('hub: connection ${c.id} exceeded its output limit')
	}
	if c.loop_out_off > 0 && c.loop_out.len + total > c.loop_out.cap {
		tail := c.loop_out.len - c.loop_out_off
		if tail > 0 {
			unsafe { vmemmove(c.loop_out.data, &u8(c.loop_out.data) + c.loop_out_off, tail) }
		}
		c.loop_out.trim(tail)
		c.loop_out_off = 0
	}
	start := c.loop_out.len
	if start + total > c.loop_out.cap {
		grow_heap(mut c.loop_out, start + total)
	}
	unsafe {
		if head.len > 0 {
			vmemcpy(&u8(c.loop_out.data) + start, head.data, head.len)
		}
		if payload.len > 0 {
			vmemcpy(&u8(c.loop_out.data) + start + head.len, payload.data, payload.len)
		}
		c.loop_out.len = start + total
	}
	if c.loop_writes_off > 0 && c.loop_writes.len + 1 > c.loop_writes.cap {
		tail := c.loop_writes.len - c.loop_writes_off
		for i in 0 .. tail {
			c.loop_writes[i] = c.loop_writes[c.loop_writes_off + i]
		}
		c.loop_writes.trim(tail)
		c.loop_writes_off = 0
	}
	if c.loop_writes.len + 1 > c.loop_writes.cap {
		grow_heap(mut c.loop_writes, c.loop_writes.len + 1)
	}
	c.loop_writes << total
	stdatomic.store_u64(&c.loop_pending, loop_pending + u64(total))
	stdatomic.store_u64(&c.loop_items, u64(c.loop_writes.len - c.loop_writes_off))
	if !c.loop_queued {
		c.loop_queued = true
		c.hub.mark_loop_dirty(c.id)
	}
}

// close_loop starts the close handshake from a callback running on the
// connection's loop. The loop flushes the queued output and performs the
// shutdown in the same turn instead of waking itself through the pipe.
pub fn (mut c Client) close_loop() {
	if !c.cas_state(.open, .closing) {
		return
	}
	mut dirty := false
	if !c.loop_queued {
		c.loop_queued = true
		dirty = true
	}
	if dirty {
		c.hub.mark_loop_dirty(c.id)
	}
}

// mark_loop_dirty adds the connection to the loop's current-turn flush list. It
// runs on the loop thread only.
fn (mut h Hub) mark_loop_dirty(id u64) {
	grow_heap(mut h.loop_dirty, h.loop_dirty.len + 1)
	h.loop_dirty << id
}

// pending_limit returns how many bytes this connection may queue before a write
// is refused. A caller that builds a message itself checks it before it hands the
// bytes over, so one oversized message is an error and not a dead connection.
pub fn (c &Client) pending_limit() int {
	if isnil(c.hub) {
		return 0
	}
	return c.hub.opts.max_pending_bytes
}

// enqueue copies `data` into the connection's reusable output buffer under the
// lock and wakes the loop. The buffer is compacted in place when its sent prefix
// leaves too little room, so a steady stream of small writes allocates nothing
// once the buffer reaches the connection's working set.
fn (mut c Client) enqueue(data []u8) ! {
	c.lock.lock()
	if c.state() != .open {
		state := c.state()
		c.lock.unlock()
		return error('hub: write on a ${state.str()} connection')
	}
	opts := c.hub.opts
	pending := (c.out.len - c.out_off) + int(stdatomic.load_u64(&c.loop_pending))
	queued := (c.writes.len - c.writes_off) + int(stdatomic.load_u64(&c.loop_items))
	if pending + data.len > opts.max_pending_bytes || queued >= opts.max_pending {
		if c.cas_state(.open, .closed) {
			c.lock.unlock()
			c.wake()
		} else {
			c.lock.unlock()
		}
		return error('hub: connection ${c.id} exceeded its output limit')
	}
	if c.out_off > 0 && c.out.len + data.len > c.out.cap {
		tail := c.out.len - c.out_off
		if tail > 0 {
			unsafe { vmemmove(c.out.data, &u8(c.out.data) + c.out_off, tail) }
		}
		c.out.trim(tail)
		c.out_off = 0
	}
	grow_heap(mut c.out, c.out.len + data.len)
	c.out << data
	if c.writes_off > 0 && c.writes.len + 1 > c.writes.cap {
		tail := c.writes.len - c.writes_off
		for i in 0 .. tail {
			c.writes[i] = c.writes[c.writes_off + i]
		}
		c.writes.trim(tail)
		c.writes_off = 0
	}
	grow_heap(mut c.writes, c.writes.len + 1)
	c.writes << data.len
	stdatomic.store_u64(&c.ext_pending, u64(c.out.len - c.out_off))
	stdatomic.store_u64(&c.ext_items, u64(c.writes.len - c.writes_off))
	c.lock.unlock()
	c.wake()
}

// wake asks the loop to flush this connection. The `queued` flag collapses the
// wake-ups of a writer that calls `write` several times before the loop runs, so
// the wake list grows with the number of connections that changed, not with the
// number of writes.
fn (mut c Client) wake() {
	c.lock.lock()
	if c.queued {
		c.lock.unlock()
		return
	}
	c.queued = true
	c.lock.unlock()
	c.hub.request_write(c.id)
}

// close flushes the queued output and then closes the writing side, and waits for
// the peer to close its side, bounded by `HubOpts.close_timeout`. It is
// idempotent and safe to call from another thread. A connection that does not
// answer within the timeout is closed anyway.
pub fn (mut c Client) close() {
	if c.cas_state(.open, .closing) {
		c.wake()
	}
}

// fd returns the descriptor the loop watches. The descriptor is fixed for the
// life of the client, so the hot path reads the cached value instead of calling
// through the Conn interface on every read and flush.
fn (c &Client) fd() int {
	return c.sock_fd
}

// new_client makes a client for a connection but does not register it, so
// `attach` can run `on_open` before the loop can see the descriptor.
fn (mut h Hub) new_client(conn Conn, handler Handler) !&Client {
	fd := conn.fd()
	set_nonblocking(fd)!
	// A pooled hub takes its ids from the pool, so a connection id is unique
	// across every loop and an application map keyed by `Client.id` stays
	// correct when connections are spread over several loops.
	mut id := h.next_id
	if isnil(h.pool) {
		h.next_id++
	} else {
		id = stdatomic.add_u64(&h.pool.next_id, 1)
	}
	read_buf := h.take_buffer()
	mut c := &Client{
		id:       id
		data:     handler.data
		hub:      h
		conn:     conn
		sock_fd:  fd
		codec:    unsafe { Codec(nil) }
		handler:  handler
		read_buf: read_buf
	}
	if conn is CodecProvider {
		provider := conn as CodecProvider
		codec := provider.codec()
		if codec != Codec(unsafe { nil }) {
			c.codec = codec
			c.has_codec = true
		}
	}
	return c
}

// watch_client starts the loop watching a client that is already in `conns`. A
// watch failure ends the client through the same path as a closed connection, so
// the descriptor and the read buffer have one owner.
fn (mut h Hub) watch_client(mut c Client) ! {
	// The loop may have finished the client between `on_open` and here (a write
	// that failed, a peer that closed); watching a released descriptor would
	// register a descriptor number the process has already reused.
	if c.id !in h.conns {
		return error('hub: connection closed before it was watched')
	}
	h.watch(Watch{
		id:       c.id
		fd:       c.fd()
		read:     true
		on_read:  conn_on_read
		on_write: conn_on_write
	}) or {
		h.finish(mut c)
		return err
	}
	c.interest_read = true
	c.interest_write = false
}

// add_conn registers a connection with the loop and returns its client. The hub
// owns the connection from here on: it reads and writes its descriptor and
// closes it through `Conn.close`.
fn (mut h Hub) add_conn(conn Conn) !&Client {
	mut c := h.new_client(conn, Handler{})!
	h.register_client(c)
	h.watch_client(mut c)!
	return c
}

// register_client adds the client to the hub map.
fn (mut h Hub) register_client(c &Client) {
	h.conns[c.id] = c
}

// take_buffer returns a read buffer from the free list, or a fresh one when the
// list is empty. The size is `HubOpts.read_buffer`, so every connection owns one
// fixed buffer and the steady state allocates nothing.
fn (mut h Hub) take_buffer() []u8 {
	if h.free_bufs.len > 0 {
		return h.free_bufs.pop()
	}
	buf := []u8{len: h.opts.read_buffer}
	return buf
}

// release_buffer returns a read buffer to the free list, or frees it when the
// list is full. The list is bounded, so a process that closes more connections
// than it keeps does not hold every buffer it ever allocated.
fn (mut h Hub) release_buffer(buf []u8) {
	if buf.len > 0 && h.free_bufs.len < hub_free_bufs {
		grow_heap(mut h.free_bufs, h.free_bufs.len + 1)
		h.free_bufs << buf
	} else if buf.len > 0 {
		free_heap(buf)
	}
}

// request_write wakes the loop and names the connection whose queue changed. The
// list is appended under a lock and drained by the loop, so another thread never
// touches the hub's maps. The wake byte is written under the same lock that
// close takes before it releases the pipe, so a writer cannot write to a
// descriptor number the process has already reused.
fn (mut h Hub) request_write(id u64) {
	h.wake_lock.lock()
	grow_heap(mut h.wake_ids, h.wake_ids.len + 1)
	h.wake_ids << id
	h.wake_locked()
	h.wake_lock.unlock()
}

// flush_wakes consumes the connections a wake named and flushes them. The ids are
// moved into a slice the hub keeps, so a steady stream of writes allocates
// nothing.
fn (mut h Hub) flush_wakes() {
	h.wake_lock.lock()
	h.wake_taken.clear()
	h.wake_taken << h.wake_ids
	h.wake_ids.clear()
	h.wake_lock.unlock()
	for id in h.wake_taken {
		mut c := h.conns[id] or { continue }
		h.flush(mut c)
	}
}

// conn_on_read is the read callback of a connection. The loop looks the client up
// by the registration id, so a connection that closed in an earlier callback of
// the same turn is skipped.
fn conn_on_read(mut h Hub, id u64) {
	mut c := h.conns[id] or { return }
	h.read_conn(mut c)
}

// conn_on_write is the writable callback of a connection.
fn conn_on_write(mut h Hub, id u64) {
	mut c := h.conns[id] or { return }
	h.flush(mut c)
}

// conn_on_timeout is the close-handshake timer of a connection: a peer that did
// not answer the close within `HubOpts.close_timeout` is closed anyway.
fn conn_on_timeout(mut h Hub, id u64) {
	mut c := h.conns[id] or { return }
	c.lock.lock()
	c.timer_armed = false
	c.lock.unlock()
	closing := c.state() == .closing
	if closing {
		h.finish(mut c)
	}
}

// read_conn reads what the peer sent. The bytes are dropped here because the
// protocol that consumes them is a layer on the connection; the buffer, the cap
// and the free list are the connection's. A zero read is the peer's close and
// finishes the connection, whatever its state.
fn (mut h Hub) read_conn(mut c Client) {
	state := c.state()
	if state == .closed {
		h.finish(mut c)
		return
	}
	if c.has_codec {
		h.read_conn_codec(mut c)
		return
	}
	n := unsafe { C.recv(c.fd(), c.read_buf.data, uint(c.read_buf.len), 0) }
	if n > 0 {
		if state == .open && !h.call_data(mut c, c.read_buf[..n]) {
			h.finish(mut c)
		}
		return
	}
	if n == 0 {
		h.finish(mut c)
		return
	}
	code := C.errno
	if code == C.EAGAIN || code == C.EWOULDBLOCK || code == C.EINTR {
		return
	}
	h.finish(mut c)
}

// read_conn_codec reads plaintext through an optional codec. It drains pending
// plaintext in the same event and leaves the read interest on, arming the write
// direction when the codec asks for it.
fn (mut h Hub) read_conn_codec(mut c Client) {
	for {
		state := c.state()
		if state == .closed {
			h.finish(mut c)
			return
		}
		res := c.codec.read_nonblock(mut c.read_buf)
		match res.status {
			.ok {
				if res.n <= 0 {
					h.finish(mut c)
					return
				}
				if state == .open && !h.call_data(mut c, c.read_buf[..res.n]) {
					h.finish(mut c)
					return
				}
				if c.id !in h.conns {
					return
				}
				if !c.codec.has_pending() {
					break
				}
			}
			.want_read {
				break
			}
			.want_write {
				if c.id in h.conns {
					h.set_interest_client(mut c, true, true) or { h.finish(mut c) }
				}
				return
			}
			.eof, .failed {
				h.finish(mut c)
				return
			}
		}
	}
	if c.id !in h.conns {
		return
	}
	if c.codec.want_write() || (stdatomic.load_u64(&c.ext_pending) > 0 && !c.codec.want_read())
		|| (c.loop_out.len > c.loop_out_off && !c.codec.want_read()) {
		h.flush(mut c)
		return
	}
	h.set_interest_client(mut c, true, c.codec.want_write()) or { h.finish(mut c) }
}

// flush_codec is flush for a connection with an optional codec: the queued
// plaintext is handed to the codec, which reports partial acceptance and the
// direction it needs next.
fn (mut h Hub) flush_codec(mut c Client) {
	if c.state() == .closed {
		h.finish(mut c)
		return
	}
	mut failed := false
	mut ext_pending := stdatomic.load_u64(&c.ext_pending)
	if ext_pending > 0 {
		c.lock.lock()
		for c.out.len > c.out_off {
			res := c.codec.write_nonblock(c.out[c.out_off..])
			if res.status == .ok {
				if res.n <= 0 {
					failed = true
					break
				}
				c.out_off += res.n
				c.consume_writes(res.n)
				if c.out_off == c.out.len {
					c.out.clear()
					c.out_off = 0
				}
				stdatomic.store_u64(&c.ext_pending, u64(c.out.len - c.out_off))
				stdatomic.store_u64(&c.ext_items, u64(c.writes.len - c.writes_off))
				continue
			}
			if res.status == .want_write || res.status == .want_read {
				break
			}
			failed = true
			c.set_state(.closed)
			break
		}
		c.queued = false
		ext_pending = u64(c.out.len - c.out_off)
		stdatomic.store_u64(&c.ext_pending, ext_pending)
		stdatomic.store_u64(&c.ext_items, u64(c.writes.len - c.writes_off))
		c.lock.unlock()
	}
	if !failed && ext_pending == 0 {
		for c.loop_out.len > c.loop_out_off {
			res := c.codec.write_nonblock(c.loop_out[c.loop_out_off..])
			if res.status == .ok {
				if res.n <= 0 {
					failed = true
					break
				}
				c.loop_out_off += res.n
				c.consume_loop_writes(res.n)
				if c.loop_out_off == c.loop_out.len {
					c.loop_out.clear()
					c.loop_out_off = 0
				}
				stdatomic.store_u64(&c.loop_pending, u64(c.loop_out.len - c.loop_out_off))
				stdatomic.store_u64(&c.loop_items, u64(c.loop_writes.len - c.loop_writes_off))
				continue
			}
			if res.status == .want_write || res.status == .want_read {
				break
			}
			failed = true
			c.set_state(.closed)
			break
		}
	}
	empty := stdatomic.load_u64(&c.ext_pending) == 0 && c.loop_out.len == c.loop_out_off
	state := c.state()
	shutting_down := state == .closing && empty && !c.shutdown_sent
	arm := shutting_down && !c.timer_armed
	if shutting_down {
		c.shutdown_sent = true
	}
	if arm {
		c.timer_armed = true
	}
	c.loop_queued = false
	if failed {
		h.finish(mut c)
		return
	}
	if shutting_down {
		C.shutdown(c.fd(), C.SHUT_WR)
		if arm {
			h.add_timer(c.id, h.now() + duration_ns(h.opts.close_timeout), conn_on_timeout)
		}
	}
	write := c.codec.want_write() || (!empty && !c.codec.want_read())
	h.set_interest_client(mut c, true, write) or { h.finish(mut c) }
}

// set_interest_client changes the interest only when the cached directions differ.
// A steady WebSocket echo stays at read=true, write=false after its first flush,
// so the common flush pays no map lookup or backend call at all.
fn (mut h Hub) set_interest_client(mut c Client, read bool, write bool) ! {
	if c.interest_read == read && c.interest_write == write {
		return
	}
	h.set_interest(c.id, read, write)!
}

// flush writes what the socket takes from the output buffer and re-arms the
// interest. A partial write advances the sent offset and keeps the writable
// interest, so the next writable event continues where this one stopped. A
// connection in `closing` state with an empty queue shuts the writing side down
// and arms the close-handshake timer.
fn (mut h Hub) flush(mut c Client) {
	if c.state() == .closed {
		h.finish(mut c)
		return
	}
	if c.has_codec {
		h.flush_codec(mut c)
		return
	}
	fd := c.fd()
	mut failed := false
	mut ext_pending := stdatomic.load_u64(&c.ext_pending)
	if ext_pending > 0 {
		c.lock.lock()
		for c.out.len > c.out_off {
			head := unsafe { &u8(c.out.data) + c.out_off }
			avail := c.out.len - c.out_off
			sent := int(unsafe { C.send(fd, head, uint(avail), C.MSG_NOSIGNAL) })
			if sent > 0 {
				if sent == avail {
					c.out.clear()
					c.out_off = 0
					c.writes.clear()
					c.writes_off = 0
				} else {
					c.out_off += sent
					c.consume_writes(sent)
				}
				continue
			}
			if sent < 0 {
				code := C.errno
				if code == C.EINTR {
					continue
				}
				if code == C.EAGAIN || code == C.EWOULDBLOCK {
					break
				}
			}
			failed = true
			c.set_state(.closed)
			break
		}
		c.queued = false
		ext_pending = u64(c.out.len - c.out_off)
		stdatomic.store_u64(&c.ext_pending, ext_pending)
		stdatomic.store_u64(&c.ext_items, u64(c.writes.len - c.writes_off))
		c.lock.unlock()
	}
	// Loop-owned writes are touched only by this thread. When the external queue
	// is drained, the hot path sends them without taking the client lock.
	if !failed && ext_pending == 0 {
		mut loop_changed := false
		for c.loop_out.len > c.loop_out_off {
			head := unsafe { &u8(c.loop_out.data) + c.loop_out_off }
			avail := c.loop_out.len - c.loop_out_off
			sent := int(unsafe { C.send(fd, head, uint(avail), C.MSG_NOSIGNAL) })
			if sent > 0 {
				loop_changed = true
				if sent == avail {
					c.loop_out.clear()
					c.loop_out_off = 0
					c.loop_writes.clear()
					c.loop_writes_off = 0
				} else {
					c.loop_out_off += sent
					c.consume_loop_writes(sent)
				}
				continue
			}
			if sent < 0 {
				code := C.errno
				if code == C.EINTR {
					continue
				}
				if code == C.EAGAIN || code == C.EWOULDBLOCK {
					break
				}
			}
			failed = true
			c.set_state(.closed)
			break
		}
		if loop_changed {
			stdatomic.store_u64(&c.loop_pending, u64(c.loop_out.len - c.loop_out_off))
			stdatomic.store_u64(&c.loop_items, u64(c.loop_writes.len - c.loop_writes_off))
		}
	}
	empty := ext_pending == 0 && c.loop_out.len == c.loop_out_off
	state := c.state()
	shutting_down := state == .closing && empty && !c.shutdown_sent
	arm := shutting_down && !c.timer_armed
	if shutting_down {
		c.shutdown_sent = true
	}
	if arm {
		c.timer_armed = true
	}
	c.loop_queued = false
	if failed {
		h.finish(mut c)
		return
	}
	if shutting_down {
		C.shutdown(fd, C.SHUT_WR)
		if arm {
			h.add_timer(c.id, h.now() + duration_ns(h.opts.close_timeout), conn_on_timeout)
		}
	}
	h.set_interest_client(mut c, true, !empty) or { h.finish(mut c) }
}

// consume_writes drops the queued write lengths covered by `sent` bytes. The
// caller holds the lock. The slice keeps its capacity, so the next write appends
// without allocating.
fn (mut c Client) consume_writes(sent int) {
	mut left := sent
	for left > 0 && c.writes_off < c.writes.len {
		front := c.writes[c.writes_off]
		if left >= front {
			left -= front
			c.writes_off++
		} else {
			c.writes[c.writes_off] = front - left
			left = 0
		}
	}
	if c.writes_off == c.writes.len {
		c.writes.clear()
		c.writes_off = 0
	}
}

// consume_loop_writes drops the loop-owned write lengths covered by `sent`.
fn (mut c Client) consume_loop_writes(sent int) {
	mut left := sent
	for left > 0 && c.loop_writes_off < c.loop_writes.len {
		front := c.loop_writes[c.loop_writes_off]
		if left >= front {
			left -= front
			c.loop_writes_off++
		} else {
			c.loop_writes[c.loop_writes_off] = front - left
			left = 0
		}
	}
	if c.loop_writes_off == c.loop_writes.len {
		c.loop_writes.clear()
		c.loop_writes_off = 0
	}
}

// release_client frees the per-connection buffers and the Client itself. The
// caller has already detached the client from the loop's maps and callbacks.
fn (mut h Hub) release_client(mut c Client) {
	h.release_buffer(c.read_buf)
	free_heap(c.out)
	free_heap(c.writes)
	free_heap(c.loop_out)
	free_heap(c.loop_writes)
	for topic in c.topics {
		free_heap_string(topic)
	}
	free_heap(c.topics)
	free_heap_client(c)
}

// finish releases a connection: it leaves the loop, its adapter closes it and its
// read buffer goes back to the free list. The lookup in `conns` is the guard, so a
// second finish for the same connection does nothing.
fn (mut h Hub) finish(mut c Client) {
	c.set_state(.closed)
	c.lock.lock()
	topics := c.topics
	c.topics = []string{}
	c.lock.unlock()
	if c.id !in h.conns {
		return
	}
	h.conns.delete(c.id)
	h.remove_timer(c.id)
	h.unwatch(c.id) or {}
	h.unsubscribe_all(c.id, topics)
	h.call_close(mut c)
	c.conn.close() or {}
	if !isnil(h.opts.on_conn_close) {
		h.opts.on_conn_close(c.conn)
	}
	if !isnil(h.transport_close) {
		h.transport_close(c.conn)
	}
	free_heap(topics)
	h.release_client(mut c)
}

// set_interest changes the directions the loop watches for a registration. A
// descriptor that is no longer registered is left alone, so a close path can call
// it unconditionally. It is what a caller that drives its own descriptors uses
// after a partial write: the read interest stays on and the writable one is armed
// until the queue drains.
pub fn (mut h Hub) set_interest(id u64, read bool, write bool) ! {
	fd := h.ids[id] or { return }
	mut w := h.watches[fd] or { return }
	if w.read == read && w.write == write {
		return
	}
	w.read = read
	w.write = write
	h.backend.set(fd, read, write)!
	h.watches[fd] = w
	if id in h.conns {
		mut c := h.conns[id] or { return }
		c.interest_read = read
		c.interest_write = write
	}
}
