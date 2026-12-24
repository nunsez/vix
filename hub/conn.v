module hub

#include <sys/socket.h>
#include <errno.h>

import os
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
const hub_free_bufs = 256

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
	handler           Handler
	topics            []string
	state             ConnState = .open
	read_buf          []u8
	lock              sync.Mutex
	out               []u8
	out_off           int
	writes            []int
	writes_off        int
	queued            bool
	shutdown_sent     bool
	shutdown_notified bool
	timer_armed       bool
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
	if c.state != .open {
		state := c.state
		c.lock.unlock()
		return error('hub: write on a ${state.str()} connection')
	}
	opts := c.hub.opts
	pending := c.out.len - c.out_off
	queued := c.writes.len - c.writes_off
	if pending + data.len > opts.max_pending_bytes || queued >= opts.max_pending {
		c.state = .closed
		c.lock.unlock()
		c.wake()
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
	c.lock.lock()
	if c.state != .open {
		c.lock.unlock()
		return
	}
	c.state = .closing
	c.lock.unlock()
	c.wake()
}

// fd returns the descriptor the loop watches.
fn (c &Client) fd() int {
	return c.conn.fd()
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
	mut scope := heap_scope()
	c := &Client{
		id:       id
		data:     handler.data
		hub:      h
		conn:     conn
		handler:  handler
		read_buf: read_buf
	}
	scope.end()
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

// register_client adds the client to the hub map under a heap scope, so the map
// storage and the pointer it holds stay visible to the GC in a prealloc build.
fn (mut h Hub) register_client(c &Client) {
	mut scope := heap_scope()
	h.conns[c.id] = c
	scope.end()
}

// take_buffer returns a read buffer from the free list, or a fresh one when the
// list is empty. The size is `HubOpts.read_buffer`, so every connection owns one
// fixed buffer and the steady state allocates nothing.
fn (mut h Hub) take_buffer() []u8 {
	if h.free_bufs.len > 0 {
		return h.free_bufs.pop()
	}
	mut scope := heap_scope()
	buf := []u8{len: h.opts.read_buffer}
	scope.end()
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
	if h.wake_write >= 0 {
		os.fd_write(h.wake_write, 'x')
	}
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
	closing := c.state == .closing
	c.lock.unlock()
	if closing {
		h.finish(mut c)
	}
}

// read_conn reads what the peer sent. The bytes are dropped here because the
// protocol that consumes them is a layer on the connection; the buffer, the cap
// and the free list are the connection's. A zero read is the peer's close and
// finishes the connection, whatever its state.
fn (mut h Hub) read_conn(mut c Client) {
	c.lock.lock()
	state := c.state
	c.lock.unlock()
	if state == .closed {
		h.finish(mut c)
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

// flush writes what the socket takes from the output buffer and re-arms the
// interest. A partial write advances the sent offset and keeps the writable
// interest, so the next writable event continues where this one stopped. A
// connection in `closing` state with an empty queue shuts the writing side down
// and arms the close-handshake timer.
fn (mut h Hub) flush(mut c Client) {
	c.lock.lock()
	if c.state == .closed {
		c.lock.unlock()
		h.finish(mut c)
		return
	}
	fd := c.fd()
	mut failed := false
	for c.out.len > c.out_off {
		head := unsafe { &u8(c.out.data) + c.out_off }
		avail := c.out.len - c.out_off
		sent := int(unsafe { C.send(fd, head, uint(avail), C.MSG_NOSIGNAL) })
		if sent > 0 {
			c.out_off += sent
			c.consume_writes(sent)
			if c.out_off == c.out.len {
				c.out.clear()
				c.out_off = 0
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
		c.state = .closed
		break
	}
	empty := c.out.len == c.out_off
	shutting_down := c.state == .closing && empty && !c.shutdown_sent
	arm := shutting_down && !c.timer_armed
	if shutting_down {
		c.shutdown_sent = true
	}
	if arm {
		c.timer_armed = true
	}
	c.queued = false
	c.lock.unlock()
	if failed {
		h.finish(mut c)
		return
	}
	if shutting_down {
		C.shutdown(fd, C.SHUT_WR)
		if arm {
			h.add_timer(c.id, h.now() + duration_ms(h.opts.close_timeout), conn_on_timeout)
		}
	}
	h.set_interest(c.id, true, !empty) or { h.finish(mut c) }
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

// finish releases a connection: it leaves the loop, its adapter closes it and its
// read buffer goes back to the free list. The lookup in `conns` is the guard, so a
// second finish for the same connection does nothing.
fn (mut h Hub) finish(mut c Client) {
	c.lock.lock()
	c.state = .closed
	topics := c.topics
	c.topics = []string{}
	c.lock.unlock()
	if c.id !in h.conns {
		return
	}
	mut scope := heap_scope()
	h.conns.delete(c.id)
	scope.end()
	h.remove_timer(c.id)
	h.unwatch(c.id) or {}
	h.unsubscribe_all(c.id, topics)
	h.call_close(mut c)
	c.conn.close() or {}
	if h.opts.on_conn_close != unsafe { nil } {
		h.opts.on_conn_close(c.conn)
	}
	h.release_buffer(c.read_buf)
	free_heap(c.out)
	free_heap(c.writes)
	free_heap(topics)
	free_heap_client(c)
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
}
