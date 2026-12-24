module hub

import os
import sync.stdatomic
import time

// Handler is the protocol a connection is attached with. Every callback is
// optional and runs on the loop thread, so none of them may block: a callback
// that waits holds every other connection on the loop.
//
// `on_data` receives a slice of the connection's read buffer, valid only for the
// call; a handler that keeps the bytes must copy them. A callback that panics is
// caught, logged and closes only its own connection.
pub struct Handler {
pub:
	// data is the initial value of `Client.data`, so a handler written as plain
	// functions can reach its per-connection state without a closure.
	data voidptr
	// on_open runs once, before the loop watches the descriptor, so it can write
	// a greeting without racing the first read.
	on_open fn (mut c Client) = unsafe { nil }
	// on_data runs for every read the loop takes from the descriptor.
	on_data fn (mut c Client, data []u8) = unsafe { nil }
	// on_close runs once when the connection ends, whatever ended it.
	on_close fn (mut c Client) = unsafe { nil }
	// on_tick runs every `tick`, on the loop thread.
	on_tick fn (mut c Client) = unsafe { nil }
	// on_shutdown runs once when the hub is about to close the connection on
	// shutdown, before the close handshake starts. A protocol uses it to write
	// its own close frame while the connection is still open; the hub closes the
	// connection afterwards, so a callback must not call `Client.close`.
	on_shutdown fn (mut c Client) = unsafe { nil }
	// tick is how often on_tick runs. Zero disables it.
	tick time.Duration
}

// PublishRef counts the loops that still own one shared publish message.
struct PublishRef {
mut:
	refs u64
}

// Publish is one message waiting for the loop to fan it out. `publish` copies the
// bytes once and every loop shares that copy; the last loop to finish releases
// it.
struct Publish {
	topic string
	data  []u8
	ref   &PublishRef = unsafe { nil }
}

// release_publish drops one owner of a publish message and frees the shared copy
// when no loop is left.
fn (mut h Hub) release_publish(p Publish) {
	if isnil(p.ref) {
		return
	}
	if stdatomic.sub_u64(&p.ref.refs, 1) != 0 {
		return
	}
	mut scope := heap_scope()
	free_heap_string(p.topic)
	free_heap(p.data)
	free_heap_ptr(p.ref)
	scope.end()
}

// attach takes ownership of a connection, attaches `handler` and returns its
// client. `on_open` runs before the descriptor is watched, so a write there is
// queued and flushed by the attach itself; a panic in it closes the connection
// and is returned as an error. The hub closes the connection when the handler,
// the peer or a limit ends it.
pub fn (mut h Hub) attach(conn Conn, handler Handler) !&Client {
	mut c := h.new_client(conn, handler)!
	// The client is in `conns` before `on_open` so a publish cannot miss a
	// subscriber that has already joined a topic, and the descriptor is watched
	// only after `on_open`, so a read cannot race it.
	h.register_client(c)
	if !h.call_open(mut c) {
		h.finish(mut c)
		return error('hub: on_open panicked')
	}
	h.watch_client(mut c)!
	if handler.tick > 0 {
		h.arm_tick(mut c)
	}
	h.flush(mut c)
	return c
}

// subscribe adds the connection to `topic`. It is safe to call from a callback or
// another thread, and a connection that is already subscribed is left unchanged.
pub fn (mut c Client) subscribe(topic string) ! {
	// The client lock is held across the map update, in the same order `finish`
	// takes them, so a close cannot slip between the topic list and the map and
	// leave a dead id behind.
	c.lock.lock()
	if c.state() != .open {
		state := c.state()
		c.lock.unlock()
		return error('hub: subscribe on a ${state.str()} connection')
	}
	if topic !in c.topics {
		// The caller's string may point into a request arena or another
		// temporary buffer, while the client and the hub keep the topic until
		// the connection ends. Allocate the copy and the slices on the ordinary
		// heap so they outlive the caller's arena and the hub loop's arena.
		mut scope := heap_scope()
		owned := topic.clone()
		grow_heap(mut c.topics, c.topics.len + 1)
		c.topics << owned
		c.hub.sub_lock.lock()
		mut ids := c.hub.topics[owned] or { []u64{} }
		if c.id !in ids {
			grow_heap(mut ids, ids.len + 1)
			ids << c.id
		}
		c.hub.topics[owned] = ids
		c.hub.sub_lock.unlock()
		scope.end()
	}
	c.lock.unlock()
}

// unsubscribe removes the connection from `topic`. It is idempotent and safe from
// any thread.
pub fn (mut c Client) unsubscribe(topic string) {
	c.lock.lock()
	idx := c.topics.index(topic)
	if idx >= 0 {
		owned := c.topics[idx]
		c.topics.delete(idx)
		c.hub.sub_lock.lock()
		c.hub.remove_subscriber_locked(owned, c.id)
		c.hub.sub_lock.unlock()
		free_heap_string(owned)
	}
	c.lock.unlock()
}

// publish sends `data` to every connection subscribed to `topic`. It is safe to
// call from another thread or from a callback; the bytes are copied and delivered
// by the loop, so a subscriber that cannot keep up is closed by its own limits
// rather than blocking the publisher.
pub fn (mut h Hub) publish(topic string, data []u8) {
	if !isnil(h.pool) {
		h.pool.publish(topic, data)
		return
	}
	mut scope := heap_scope()
	p := Publish{
		topic: topic.clone()
		data:  data.clone()
		ref:   &PublishRef{
			refs: 1
		}
	}
	scope.end()
	h.enqueue_publish(p)
}

// enqueue_publish adds a publish message to this loop's queue and wakes it. The
// caller already owns one reference in `p.ref`.
fn (mut h Hub) enqueue_publish(p Publish) {
	h.wake_lock.lock()
	if h.wake_write < 0 {
		h.wake_lock.unlock()
		h.release_publish(p)
		return
	}
	mut scope := heap_scope()
	grow_heap(mut h.publishes, h.publishes.len + 1)
	h.publishes << p
	scope.end()
	os.fd_write(h.wake_write, 'x')
	h.wake_lock.unlock()
}

// flush_publishes delivers the messages `publish` queued. It runs on the loop
// thread, so a subscriber is written with the same path a handler uses.
fn (mut h Hub) flush_publishes() {
	h.wake_lock.lock()
	h.publish_taken.clear()
	h.publish_taken << h.publishes
	h.publishes.clear()
	h.wake_lock.unlock()
	for p in h.publish_taken {
		h.sub_lock.lock()
		h.publish_ids.clear()
		h.publish_ids << h.topics[p.topic]
		h.sub_lock.unlock()
		for id in h.publish_ids {
			mut c := h.conns[id] or { continue }
			c.write_loop(p.data) or {}
		}
		h.release_publish(p)
	}
	h.publish_taken.clear()
}

// remove_subscriber_locked removes one id from a topic. The caller holds
// `sub_lock`.
fn (mut h Hub) remove_subscriber_locked(topic string, id u64) {
	ids := h.topics[topic] or { return }
	mut scope := heap_scope()
	mut kept := []u64{cap: ids.len}
	for x in ids {
		if x != id {
			kept << x
		}
	}
	if kept.len == 0 {
		h.topics.delete(topic)
		free_heap(kept)
	} else {
		h.topics[topic] = kept
	}
	free_heap(ids)
	scope.end()
}

// unsubscribe_all removes a connection from every topic it joined. It runs when
// the connection ends, so a closed client is not kept alive by the map.
fn (mut h Hub) unsubscribe_all(id u64, topics []string) {
	if topics.len == 0 {
		return
	}
	h.sub_lock.lock()
	for topic in topics {
		h.remove_subscriber_locked(topic, id)
	}
	h.sub_lock.unlock()
	for topic in topics {
		free_heap_string(topic)
	}
}

// arm_tick schedules the next on_tick for a connection that is still open.
fn (mut h Hub) arm_tick(mut c Client) {
	c.lock.lock()
	tick := c.handler.tick
	open := c.state() == .open
	c.lock.unlock()
	if tick > 0 && open {
		h.add_timer(c.id, h.now() + duration_ms(tick), conn_on_tick)
	}
}

// conn_on_tick runs the per-connection timer and schedules the next one. A
// callback that closes the connection is not re-armed.
fn conn_on_tick(mut h Hub, id u64) {
	mut c := h.conns[id] or { return }
	if !h.call_tick(mut c) {
		h.finish(mut c)
		return
	}
	h.arm_tick(mut c)
}

// call_open runs `on_open` under a recover frame. It returns false when the
// callback panicked, so attach can close the connection.
fn (mut h Hub) call_open(mut c Client) bool {
	mut ok := true
	defer {
		if msg := recover() {
			eprintln('hub: on_open panicked: ${msg}')
			ok = false
		}
	}
	if !isnil(c.handler.on_open) {
		c.handler.on_open(mut c)
	}
	return ok
}

// call_data runs `on_data` under a recover frame. It returns false when the
// callback panicked, so the caller can close only this connection.
fn (mut h Hub) call_data(mut c Client, data []u8) bool {
	mut ok := true
	defer {
		if msg := recover() {
			eprintln('hub: on_data panicked: ${msg}')
			ok = false
		}
	}
	if !isnil(c.handler.on_data) {
		c.handler.on_data(mut c, data)
	}
	return ok
}

// call_tick runs `on_tick` under a recover frame.
fn (mut h Hub) call_tick(mut c Client) bool {
	mut ok := true
	defer {
		if msg := recover() {
			eprintln('hub: on_tick panicked: ${msg}')
			ok = false
		}
	}
	if !isnil(c.handler.on_tick) {
		c.handler.on_tick(mut c)
	}
	return ok
}

// call_shutdown runs `on_shutdown` under a recover frame. A panic there is logged
// and the connection still closes.
fn (mut h Hub) call_shutdown(mut c Client) {
	c.lock.lock()
	if c.shutdown_notified {
		c.lock.unlock()
		return
	}
	c.shutdown_notified = true
	c.lock.unlock()
	defer {
		if msg := recover() {
			eprintln('hub: on_shutdown panicked: ${msg}')
		}
	}
	if !isnil(c.handler.on_shutdown) {
		c.handler.on_shutdown(mut c)
	}
}

// call_close runs `on_close` under a recover frame. A panic there is logged and
// the connection still closes.
fn (mut h Hub) call_close(mut c Client) {
	defer {
		if msg := recover() {
			eprintln('hub: on_close panicked: ${msg}')
		}
	}
	if !isnil(c.handler.on_close) {
		c.handler.on_close(mut c)
	}
}
