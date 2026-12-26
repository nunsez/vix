module hub

#include <errno.h>
#include <fcntl.h>

import os
import sync
import sync.stdatomic
import time

fn C.fcntl(fd i32, cmd i32, arg ...voidptr) i32

fn C.read(fd i32, buf voidptr, count u32) int

// HubOpts configures a hub.
@[params]
pub struct HubOpts {
pub mut:
	// now is the clock a timer deadline is compared against, in milliseconds
	// since the Unix epoch. A test injects a clock it advances itself, so a
	// timer fires without a real sleep. The default is the system clock.
	now fn () i64 = default_now
	// read_buffer is the size of the buffer each connection owns. It is the
	// memory an idle connection costs, so it is a deployment choice: the default
	// is the largest size that stays in one allocator size class, and a
	// deployment that reads large messages raises it.
	read_buffer int = hub_default_read_buffer
	// max_pending_bytes is the queued output a connection may hold before it is
	// closed instead of allowed to grow the process.
	max_pending_bytes int = hub_default_max_pending_bytes
	// max_pending is how many queued writes a connection may hold. It bounds the
	// number of items, where max_pending_bytes bounds their size.
	max_pending int = hub_default_max_pending
	// close_timeout bounds the wait for a peer to answer a close.
	close_timeout time.Duration = hub_default_close_timeout
	// user_data is the caller's own value, handed back by `user_data()`. A caller
	// that drives its own descriptors through a watch gets it from the loop its
	// callbacks receive, which is the only state those callbacks can reach.
	user_data voidptr = unsafe { nil }
	// on_conn_close is called after the hub closes a connection's descriptor. A
	// transport whose Conn owns a separate heap handle uses it to release that
	// handle after close.
	on_conn_close fn (conn Conn) = unsafe { nil }
	// workers is the number of event loops a pool created with `new_pool` starts.
	// Zero resolves to one loop per available CPU; on Linux that is the process
	// affinity mask, so a container cpuset is respected. A single `Hub` created
	// with `new` always has one loop and ignores this field.
	workers int
}

// Event is one readiness notification a backend returns: the descriptor and the
// directions that are ready.
struct Event {
	fd       int
	readable bool
	writable bool
}

// hub_max_events bounds one backend turn, so a busy loop cannot starve timers for
// longer than the time it takes to handle this many descriptors. It is also the
// capacity of the event slice the hub reuses.
const hub_max_events = 256

// EventFn is what a watched descriptor runs when one of its directions is ready.
// It runs on the loop thread and receives the registration id of the watch. It
// must not block: a callback that waits holds every other descriptor on the loop.
pub type EventFn = fn (mut h Hub, id u64)

// Watch is one descriptor the loop watches and the callbacks it runs. The id is
// the caller's registration identity and is not the descriptor, because a
// closed descriptor can be reused by the next connection.
//
// A caller that drives its own connections — a transport, rather than the pub/sub
// clients this package ships — builds a watch per descriptor and keeps the state
// the callbacks read. The hub owns the backend, the timers and the wake pipe, so
// a pool (`new_pool`) is the way to get several loops; a hand-rolled second loop
// would duplicate all three.
pub struct Watch {
pub mut:
	id       u64
	fd       int
	read     bool
	write    bool
	on_read  EventFn = unsafe { nil }
	on_write EventFn = unsafe { nil }
}

// Hub is one event loop: the backend descriptor, the descriptors it watches, a
// self-pipe that wakes it from another thread and a heap of timers. It is
// created with new and owned by the application that runs it; the zero value is
// not usable. A pool created with new_pool owns several independent hubs and
// routes connections and publishes across them.
pub struct Hub {
	opts HubOpts
mut:
	// pool is the pool this loop belongs to, or nil for a standalone hub. A
	// publish from a pooled loop fans out to every loop in the pool.
	pool &Pool = unsafe { nil }
	// transport is the state a transport keeps for callbacks that receive only
	// the loop; transport_close is its hook for releasing a detached connection
	// after the loop closes its descriptor.
	transport        voidptr
	transport_close  fn (conn Conn) = unsafe { nil }
	backend          Backend
	wake_read        int = -1
	wake_write       int = -1
	watches          map[int]Watch
	ids              map[u64]int
	user_data        voidptr
	timers           TimerHeap
	events           []Event
	stopped          u64
	conns            map[u64]&Client
	free_bufs        [][]u8
	next_id          u64 = 1
	wake_lock        sync.Mutex
	wake_pending     u64
	wake_ids         []u64
	wake_taken       []u64
	sub_lock         sync.Mutex
	topics           map[string][]u64
	publish_ids      []u64
	publishes        []Publish
	publish_taken    []Publish
	post_lock        sync.Mutex
	posts            []Post
	post_taken       []Post
	has_posts        u64
	loop_dirty       []u64
	loop_dirty_taken []u64
}

// new creates a hub with its backend and the self-pipe a stop writes to. The
// self-pipe is watched by the same backend as every connection, so a wake-up
// from another thread is one byte on a descriptor and not a second wait path
// per operating system. Both pipe ends are non-blocking: a wake never blocks the
// writer, and the loop drains until the pipe is empty.
pub fn new(opts HubOpts) !&Hub {
	resolved := HubOpts{
		user_data:         opts.user_data
		now:               opts.now
		read_buffer:       int(above_zero(i64(opts.read_buffer), hub_default_read_buffer))
		max_pending_bytes: int(above_zero(i64(opts.max_pending_bytes), hub_default_max_pending_bytes))
		max_pending:       int(above_zero(i64(opts.max_pending), hub_default_max_pending))
		close_timeout:     time.Duration(above_zero(i64(opts.close_timeout), hub_default_close_timeout))
		on_conn_close:     opts.on_conn_close
	}
	mut backend := new_backend()!
	pipe := os.pipe() or {
		backend.close()
		return err
	}
	// The loop's state is referenced by detached connections and by the hub
	// itself; allocate it on the ordinary heap so a GC build traces it instead
	// of losing it behind an arena that the collector does not scan.
	mut scope := heap_scope()
	h := &Hub{
		opts:       resolved
		user_data:  resolved.user_data
		backend:    backend
		wake_read:  pipe.read_fd
		wake_write: pipe.write_fd
		events:     []Event{cap: hub_max_events}
	}
	scope.end()
	h.wake_nonblocking() or {
		h.close()
		return err
	}
	h.backend.add(h.wake_read, true, false) or {
		h.close()
		return err
	}
	return h
}

// run drives the loop until stop is called, closes the connections with the
// close handshake and then releases the loop's descriptors. A request path never
// calls it; the application starts it on its own thread.
pub fn (mut h Hub) run() ! {
	defer {
		stdatomic.store_u64(&h.stopped, 1)
		h.close()
	}
	for stdatomic.load_u64(&h.stopped) == 0 {
		h.poll_once(0)!
	}
	h.drain_close()!
}

// drain_close closes every connection with the handshake: it asks each client to
// close, then keeps the loop turning until the connections are gone or
// `close_timeout` passes. The handshake is what lets a peer see the end of the
// stream; the deadline is the backstop for a peer that never answers. A peer
// that closes its side ends the connection sooner, because the loop reads its
// EOF.
fn (mut h Hub) drain_close() ! {
	for id, _ in h.conns {
		mut c := h.conns[id] or { continue }
		// The protocol writes its own close frame while the connection is still
		// open; the handshake below then flushes it and shuts the writing side
		// down, so the peer sees a clean close and not a bare TCP FIN.
		h.call_shutdown(mut c)
		c.close()
	}
	deadline := h.now() + duration_ms(h.opts.close_timeout)
	for h.conns.len > 0 {
		left := deadline - h.now()
		if left <= 0 {
			break
		}
		h.poll_once(time.Duration(left) * time.millisecond)!
	}
}

// Post is one closure waiting for the loop to run it on the loop thread.
struct Post {
	cb fn (mut h Hub) = unsafe { nil }
}

// post schedules `cb` to run on the loop thread and wakes the loop. It is safe to
// call from any thread, and it is how a protocol hands the loop a connection it
// took over in a request handler: the loop, not the caller, mutates the hub's
// state, so a connection is registered without racing the loop.
//
// The closure outlives the call, and its environment is allocated where the
// closure is written, not inside `post`. A transport that runs a handler in an
// arena frees that arena when the handler returns, so `cb` is built after the
// connection was detached, which is what puts the handler on the ordinary heap;
// a closure built before the detach is the arena's and the loop runs it with
// whatever the next request on that thread captured.
pub fn (mut h Hub) post(cb fn (mut h Hub)) {
	if isnil(cb) {
		return
	}
	h.post_lock.lock()
	was_empty := h.posts.len == 0
	grow_heap(mut h.posts, h.posts.len + 1)
	h.posts << Post{
		cb: cb
	}
	stdatomic.store_u64(&h.has_posts, 1)
	h.post_lock.unlock()
	if was_empty {
		h.wake_loop()
	}
}

// post_from_loop queues `cb` on the loop thread without waking the loop. It is
// only valid when called from a callback running on this loop; the next turn
// drains the post before waiting for readiness.
pub fn (mut h Hub) post_from_loop(cb fn (mut h Hub)) {
	if isnil(cb) {
		return
	}
	h.post_lock.lock()
	grow_heap(mut h.posts, h.posts.len + 1)
	h.posts << Post{
		cb: cb
	}
	stdatomic.store_u64(&h.has_posts, 1)
	h.post_lock.unlock()
}

// drain_posts runs every closure queued by `post` on the loop thread. A closure
// that posts again is picked up on the next turn, not in this one.
fn (mut h Hub) drain_posts() {
	// The flag keeps the common turn, with nothing posted, off the lock.
	if stdatomic.load_u64(&h.has_posts) == 0 {
		return
	}
	h.post_lock.lock()
	if h.posts.len == 0 {
		stdatomic.store_u64(&h.has_posts, 0)
		h.post_lock.unlock()
		return
	}
	h.post_taken << h.posts
	h.posts.clear()
	stdatomic.store_u64(&h.has_posts, 0)
	h.post_lock.unlock()
	for p in h.post_taken {
		if !isnil(p.cb) {
			p.cb(mut h)
		}
	}
	h.post_taken.clear()
}

// poll_once runs exactly one turn of the loop and returns how many readiness
// notifications and timers it handled. It waits at most `timeout`; a
// non-positive timeout waits until the nearest timer is due, or forever when
// there is none. run calls it in a loop and releases the loop's resources when
// it returns; a test drives one turn at a time with it.
pub fn (mut h Hub) poll_once(timeout time.Duration) !int {
	h.drain_posts()
	n := h.backend.wait(mut h.events, h.wait_ms(timeout))!
	mut handled := 0
	for i in 0 .. n {
		ev := h.events[i]
		if ev.fd == h.wake_read {
			h.drain_wake()
			continue
		}
		mut w := h.watches[ev.fd] or { continue }
		if ev.readable && w.read {
			if !isnil(w.on_read) {
				w.on_read(mut h, w.id)
			}
			handled++
			// The read callback may have unwatched or replaced the registration;
			// the writable branch must not run against the old one.
			w = h.watches[ev.fd] or { continue }
		}
		if ev.writable && w.write {
			if !isnil(w.on_write) {
				w.on_write(mut h, w.id)
			}
			handled++
		}
	}
	handled += h.fire_timers()
	h.flush_loop_writes()
	return handled
}

// stop asks the loop to return from run. It is safe to call from another thread,
// it does nothing on a second call, and it never closes a descriptor the loop
// thread may still be waiting on: run closes the connections with the close
// handshake and releases its own resources when it returns. An embedder that
// drives `poll_once` and calls stop must call `close` itself, because there is no
// `run` to do the handshake.
pub fn (mut h Hub) stop() {
	if !stdatomic.compare_and_swap_u64(&h.stopped, 0, 1) {
		return
	}
	h.wake_lock.lock()
	h.wake_locked()
	h.wake_lock.unlock()
}

// wake_locked writes one wake byte unless the pipe already holds one the loop
// has not consumed. The caller holds wake_lock, so a wake never reaches a
// descriptor close has released.
fn (mut h Hub) wake_locked() {
	if h.wake_write < 0 || h.wake_pending != 0 {
		return
	}
	h.wake_pending = 1
	os.fd_write(h.wake_write, 'x')
}

// wake_loop writes one byte to the self-pipe under the lock that close takes
// before it releases the pipe, so a wake never reaches a reused descriptor.
fn (mut h Hub) wake_loop() {
	h.wake_lock.lock()
	h.wake_locked()
	h.wake_lock.unlock()
}

// watch registers a descriptor with the loop. The descriptor and the
// registration id must both be unused: a duplicate would leave the earlier
// entry watched with no id to unwatch it by.
// watch registers a descriptor and the callbacks its directions run. A descriptor
// or an id that is already watched is an error, so a caller that reuses a
// registration identity must unwatch it first.
pub fn (mut h Hub) watch(w Watch) ! {
	if w.fd in h.watches {
		return error('hub: descriptor ${w.fd} is already watched')
	}
	if w.id in h.ids {
		return error('hub: registration ${w.id} is already used')
	}
	h.backend.add(w.fd, w.read, w.write)!
	mut scope := heap_scope()
	h.watches[w.fd] = w
	h.ids[w.id] = w.fd
	scope.end()
}

// unwatch removes a registration and its descriptor from the loop. An unknown id
// is not an error, so a close path can unwatch unconditionally.
// unwatch removes a registration and its descriptor from the loop. An unknown id
// is not an error, so a close path can unwatch unconditionally.
pub fn (mut h Hub) unwatch(id u64) ! {
	fd := h.ids[id] or { return }
	mut scope := heap_scope()
	h.watches.delete(fd)
	h.ids.delete(id)
	scope.end()
	// Delete the maps before the backend: the descriptor may already be closed
	// by another owner that took the connection over, and a failed backend delete
	// must not leave a stale registration behind for the next connection to reuse.
	h.backend.del(fd)!
}

// add_timer schedules a callback for a deadline in milliseconds on the loop's
// clock. Several timers may share a deadline; the heap orders them by id. A timer
// is identified by id: adding one with an id already pending replaces the old
// timer. `remove_timer` cancels a pending timer.
pub fn (mut h Hub) add_timer(id u64, deadline i64, cb TimerFn) {
	mut scope := heap_scope()
	h.timers.push(Timer{
		deadline: deadline
		id:       id
		cb:       cb
	})
	scope.end()
}

// remove_timer cancels the pending timer with `id`, if any. A callback that is
// already running cannot be stopped; a connection that ends removes its timer
// before the deadline so the heap does not keep an entry for it.
pub fn (mut h Hub) remove_timer(id u64) {
	mut scope := heap_scope()
	h.timers.remove(id)
	scope.end()
}

// wait_ms is the backend timeout: the caller's bound, narrowed to the nearest
// timer. -1 means no deadline at all and lets the backend block.
fn (mut h Hub) wait_ms(timeout time.Duration) int {
	mut ms := -1
	if timeout > 0 {
		ms = duration_ms(timeout)
	}
	if entry := h.timers.peek() {
		left := entry.deadline - h.now()
		due := if left <= 0 { 0 } else { int(left) }
		if ms < 0 || due < ms {
			ms = due
		}
	}
	return ms
}

// fire_timers runs every timer whose deadline has passed and returns how many it
// ran. A timer is removed before its callback runs, so a callback that adds a
// timer is not fired in the same turn.
fn (mut h Hub) fire_timers() int {
	mut fired := 0
	now := h.now()
	for {
		entry := h.timers.peek() or { break }
		if entry.deadline > now {
			break
		}
		mut scope := heap_scope()
		due := h.timers.pop()
		scope.end()
		if !isnil(due.cb) {
			due.cb(mut h, due.id)
		}
		fired++
	}
	return fired
}

// now reads the injected clock, falling back to the system clock when a caller
// cleared it.
// user_data returns the value the hub was created with, so a watch callback finds
// the state of the caller that registered it.
pub fn (h &Hub) user_data() voidptr {
	return h.user_data
}

// set_transport stores the state a transport needs from callbacks that receive
// only the loop, and the hook that releases a detached connection after close.
pub fn (mut h Hub) set_transport(data voidptr, on_close fn (conn Conn)) {
	h.transport = data
	h.transport_close = on_close
}

// transport_data returns the state set with `set_transport`.
pub fn (h &Hub) transport_data() voidptr {
	return h.transport
}

// now returns the loop's clock in milliseconds, which is the clock a timer
// deadline is compared against.
pub fn (h &Hub) now() i64 {
	clock := h.opts.now
	if isnil(clock) {
		return default_now()
	}
	return clock()
}

// flush_loop_writes flushes the connections whose output was appended by a
// callback on this loop, without a wake pipe or an extra event-loop turn.
fn (mut h Hub) flush_loop_writes() {
	if h.loop_dirty.len == 0 {
		return
	}
	h.loop_dirty_taken.clear()
	mut scope := heap_scope()
	h.loop_dirty_taken << h.loop_dirty
	scope.end()
	h.loop_dirty.clear()
	for id in h.loop_dirty_taken {
		mut c := h.conns[id] or { continue }
		c.lock.lock()
		c.loop_queued = false
		c.lock.unlock()
		h.flush(mut c)
	}
}

// drain_wake consumes every wake-up byte, delivers the publishes the wake named
// and flushes the connections whose queues changed. A wake that arrives while
// the queues are being drained writes its own byte and is handled on the next
// turn, so nothing queued during this turn is lost.
fn (mut h Hub) drain_wake() {
	h.drain_pipe()
	h.flush_publishes()
	h.flush_wakes()
}

// drain_pipe consumes every wake-up byte and clears the pending mark under the
// same lock writers use, so a writer that arrives after the drain writes a new
// byte and one that arrives before it is covered by this turn. Both ends of the
// pipe are non-blocking, so the loop reads until the pipe reports empty instead
// of leaving a byte that would wake the next turn.
fn (mut h Hub) drain_pipe() {
	if h.wake_read < 0 {
		return
	}
	// The loop thread drains the pipe on every wake. `os.fd_read` allocates a
	// 256-byte buffer per call and returns it as a string, which under `-prealloc`
	// is a permanent leak per wake; a stack buffer keeps the drain allocation-free.
	h.wake_lock.lock()
	mut buf := [256]u8{}
	for {
		n := C.read(h.wake_read, &buf[0], 256)
		if n < 0 && C.errno == C.EINTR {
			continue
		}
		if n <= 0 {
			break
		}
	}
	h.wake_pending = 0
	h.wake_lock.unlock()
}

// wake_nonblocking makes both ends of the self-pipe non-blocking, so a full pipe
// drops a wake byte instead of blocking the writer and the loop can drain to
// empty.
fn (mut h Hub) wake_nonblocking() ! {
	set_nonblocking(h.wake_read)!
	set_nonblocking(h.wake_write)!
}

// above_zero returns `value` when it is positive and `fallback` otherwise, so a
// zero option means the default.
fn above_zero(value i64, fallback i64) i64 {
	return if value > 0 { value } else { fallback }
}

// set_nonblocking sets O_NONBLOCK on a descriptor.
fn set_nonblocking(fd int) ! {
	flags := C.fcntl(fd, C.F_GETFL)
	if flags == -1 {
		return error('hub: fcntl(F_GETFL) failed: ${C.errno}')
	}
	if C.fcntl(fd, C.F_SETFL, flags | C.O_NONBLOCK) == -1 {
		return error('hub: fcntl(F_SETFL) failed: ${C.errno}')
	}
}

// close releases every connection, the backend and the self-pipe. It is
// idempotent: run calls it when it returns, and an embedder that drives poll_once
// calls it itself. It must not run while another thread is inside poll_once or
// run, and a hub is not usable after close.
pub fn (mut h Hub) close() {
	h.drain_posts()
	for id, _ in h.conns {
		mut c := h.conns[id] or { continue }
		h.call_shutdown(mut c)
		c.set_state(.closed)
		h.call_close(mut c)
		c.conn.close() or {}
		if !isnil(h.opts.on_conn_close) {
			h.opts.on_conn_close(c.conn)
		}
		if !isnil(h.transport_close) {
			h.transport_close(c.conn)
		}
		h.release_client(mut c)
	}
	mut scope := heap_scope()
	h.conns.clear()
	scope.end()
	for buf in h.free_bufs {
		free_heap(buf)
	}
	h.free_bufs.clear()
	h.wake_lock.lock()
	// Close the write end logically before dropping the lock: a publisher that
	// runs after this point sees -1 and releases its reference instead of
	// enqueuing into a loop that is already closing.
	wake_write := h.wake_write
	h.wake_write = -1
	h.wake_pending = 0
	pending := h.publishes
	h.publishes = []Publish{}
	h.wake_lock.unlock()
	for p in pending {
		h.release_publish(p)
	}
	for p in h.publish_taken {
		h.release_publish(p)
	}
	h.publish_taken.clear()
	h.loop_dirty.clear()
	h.loop_dirty_taken.clear()
	h.sub_lock.lock()
	topics := h.topics.keys()
	for topic in topics {
		if ids := h.topics[topic] {
			free_heap(ids)
		}
		h.topics.delete(topic)
		free_heap_string(topic)
	}
	free_heap(topics)
	h.topics.clear()
	h.sub_lock.unlock()
	h.backend.close()
	if h.wake_read >= 0 {
		os.fd_close(h.wake_read)
		h.wake_read = -1
	}
	if wake_write >= 0 {
		os.fd_close(wake_write)
	}
}
