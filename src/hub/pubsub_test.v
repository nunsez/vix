module hub

import io
import net
import time

// PubPair is a connected TCP pair for a pub/sub test: `server` is the side the
// hub owns and `peer` is the side the test drives.
struct PubPair {
mut:
	listener &net.TcpListener
	peer     &net.TcpConn
	server   &net.TcpConn
}

fn pub_pair() !PubPair {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut peer := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	return PubPair{
		listener: listener
		peer:     peer
		server:   server
	}
}

fn (mut p PubPair) close() {
	p.peer.close() or {}
	p.listener.close() or {}
}

// PubConn is the hub.Conn the tests attach: the server side of a socket pair,
// with the adapter's shutdown-then-close.
struct PubConn {
mut:
	conn &net.TcpConn
}

fn (c &PubConn) fd() int {
	return c.conn.handle
}

fn (mut c PubConn) close() ! {
	c.conn.close()!
}

fn (p &PubPair) pub_conn() PubConn {
	return PubConn{
		conn: p.server
	}
}

// PubClock is a clock a test advances itself, so on_tick is driven without a real
// sleep.
struct PubClock {
mut:
	ns i64
}

// read_n reads exactly `n` bytes from a peer with a timeout, so a test fails on a
// missing delivery instead of hanging. Each read asks only for the bytes still
// missing, so it cannot take the start of the next delivery.
fn read_n(mut conn &net.TcpConn, n int) !string {
	conn.set_read_timeout(2 * time.second)
	mut out := []u8{cap: n}
	for out.len < n {
		mut buf := []u8{len: n - out.len}
		got := conn.read(mut buf)!
		if got == 0 {
			break
		}
		out << buf[..got]
	}
	return out.bytestr()
}

fn test_a_finished_connection_cancels_its_tick_timer() ! {
	mut clock := &PubClock{
		ns: 1_000_000_000
	}
	mut h := new(
		now: fn [clock] () i64 {
			return clock.ns
		}
	)!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	mut c := h.attach(pair.pub_conn(), Handler{
		tick: 100 * time.millisecond
	})!
	h.finish(mut c)
	clock.ns = 1_100_000_000
	handled := h.poll_once(1 * time.millisecond)!
	assert handled == 0, 'a finished connection timer must be cancelled, got ${handled}'
}

fn test_publish_reaches_every_subscriber() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut one := pub_pair()!
	defer {
		one.close()
	}
	mut two := pub_pair()!
	defer {
		two.close()
	}
	a := h.attach(one.pub_conn(), Handler{})!
	b := h.attach(two.pub_conn(), Handler{})!
	a.subscribe('room')!
	b.subscribe('room')!
	h.publish('room', 'hello'.bytes())
	h.poll_once(10 * time.millisecond)!
	assert read_n(mut one.peer, 5)! == 'hello'
	assert read_n(mut two.peer, 5)! == 'hello'
}

fn test_unsubscribe_stops_delivery() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut one := pub_pair()!
	defer {
		one.close()
	}
	mut two := pub_pair()!
	defer {
		two.close()
	}
	a := h.attach(one.pub_conn(), Handler{})!
	b := h.attach(two.pub_conn(), Handler{})!
	a.subscribe('room')!
	b.subscribe('room')!
	b.unsubscribe('room')
	h.publish('room', 'x'.bytes())
	h.poll_once(10 * time.millisecond)!
	assert read_n(mut one.peer, 1)! == 'x'
	ids := h.topics['room'] or { []u64{} }
	assert ids.len == 1, 'expected one subscriber, got ${ids.len}'
	assert ids[0] == a.id, 'expected the remaining subscriber to be the one that stayed'
}

fn test_topic_strings_are_copied_by_subscribe_and_publish() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	c := h.attach(pair.pub_conn(), Handler{})!
	mut subscribe_buf := 'room'.bytes()
	subscribe_topic := unsafe { (&u8(subscribe_buf.data)).vstring_with_len(subscribe_buf.len) }
	c.subscribe(subscribe_topic)!
	for i in 0 .. subscribe_buf.len {
		subscribe_buf[i] = `x`
	}
	assert c.topics[0] == 'room', 'subscribe must copy the topic string'
	assert 'room' in h.topics, 'the topic map key must be owned by the hub'
	mut publish_buf := 'room'.bytes()
	publish_topic := unsafe { (&u8(publish_buf.data)).vstring_with_len(publish_buf.len) }
	h.publish(publish_topic, 'hello'.bytes())
	for i in 0 .. publish_buf.len {
		publish_buf[i] = `x`
	}
	assert h.publishes[0].topic == 'room', 'publish must copy the topic string'
	h.poll_once(10 * time.millisecond)!
	assert read_n(mut pair.peer, 5)! == 'hello'
}

fn test_on_open_writes_before_the_loop_watches() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	h.attach(pair.pub_conn(), Handler{
		on_open: fn (mut c Client) {
			c.write_string('welcome') or {}
		}
	})!
	assert read_n(mut pair.peer, 7)! == 'welcome'
}

fn test_on_tick_fires_for_an_idle_connection() ! {
	mut clock := &PubClock{
		ns: 1_000_000_000
	}
	mut h := new(
		now: fn [clock] () i64 {
			return clock.ns
		}
	)!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	h.attach(pair.pub_conn(), Handler{
		tick:    100 * time.millisecond
		on_tick: fn (mut c Client) {
			c.write_string('tick') or {}
		}
	})!
	clock.ns += 200_000_000
	h.poll_once(0)!
	h.poll_once(10 * time.millisecond)!
	assert read_n(mut pair.peer, 4)! == 'tick'
}

fn test_a_panicking_callback_closes_only_its_connection() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut bad := pub_pair()!
	defer {
		bad.close()
	}
	mut good := pub_pair()!
	defer {
		good.close()
	}
	bad_c := h.attach(bad.pub_conn(), Handler{
		on_data: fn (mut c Client, data []u8) {
			panic('boom')
		}
	})!
	good_c := h.attach(good.pub_conn(), Handler{
		on_data: fn (mut c Client, data []u8) {
			c.write(data) or {}
		}
	})!
	bad.peer.write('x'.bytes())!
	good.peer.write('y'.bytes())!
	// The read of each peer and the echo it queues can land in different turns,
	// because a write from a callback wakes the loop for the next one. A few
	// turns are enough for both peers, and the timeout bounds the test.
	for _ in 0 .. 5 {
		h.poll_once(10 * time.millisecond)!
	}
	assert bad_c.id !in h.conns, 'expected the panicking connection to be closed'
	assert good_c.id in h.conns, 'expected the other connection to stay'
	assert read_n(mut good.peer, 1)! == 'y'
}

fn test_publish_from_another_thread_reaches_the_loop() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	c := h.attach(pair.pub_conn(), Handler{})!
	c.subscribe('room')!
	done := chan bool{cap: 1}
	spawn fn [h, done] () {
		h.publish('room', 'thread'.bytes())
		done <- true
	}()
	_ := <-done
	h.poll_once(2 * time.second)!
	assert read_n(mut pair.peer, 6)! == 'thread'
}

fn test_on_close_runs_when_the_peer_closes() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	called := chan bool{cap: 1}
	h.attach(pair.pub_conn(), Handler{
		on_close: fn [called] (mut c Client) {
			called <- true
		}
	})!
	pair.peer.close()!
	h.poll_once(2 * time.second)!
	mut got := false
	assert called.try_pop(mut got) == .success, 'expected on_close to run when the peer closed'
	assert got, 'expected on_close to report the close'
}

fn test_a_panicking_on_open_closes_the_connection() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	mut failed := false
	h.attach(pair.pub_conn(), Handler{
		on_open: fn (mut c Client) {
			panic('open')
		}
	}) or { failed = true }
	assert failed, 'expected attach to return the on_open panic'
	assert h.conns.len == 0, 'expected the connection to be closed'
	pair.peer.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 1}
	pair.peer.read(mut buf) or { assert err is io.Eof, 'expected the peer to see the close, got "${err.msg()}"' }
}

fn test_post_runs_a_closure_on_the_loop() ! {
	mut h := new()!
	defer {
		h.close()
	}
	ran := chan bool{cap: 1}
	h.post(fn [ran] (mut h Hub) {
		ran <- true
	})
	h.poll_once(0)!
	got := <-ran
	assert got, 'the posted closure did not run'
}

struct PubShutdownCount {
mut:
	count int
}

fn (mut s PubShutdownCount) hit() {
	s.count++
}

fn test_on_shutdown_runs_once_for_a_connection_that_outlives_the_timeout() ! {
	mut h := new(close_timeout: 50 * time.millisecond)!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	shutdowns := &PubShutdownCount{}
	h.attach(pair.pub_conn(), Handler{
		on_shutdown: fn [shutdowns] (mut c Client) {
			shutdowns.hit()
			c.write([]u8{len: 900 * 1024}) or {}
		}
	})!
	h.drain_close()!
	h.close()
	assert shutdowns.count == 1, 'expected one on_shutdown call, got ${shutdowns.count}'
}

fn test_on_shutdown_writes_before_the_close_handshake() ! {
	mut h := new(close_timeout: 100 * time.millisecond)!
	defer {
		h.close()
	}
	mut pair := pub_pair()!
	defer {
		pair.close()
	}
	h.attach(pair.pub_conn(), Handler{
		on_shutdown: fn (mut c Client) {
			c.write_string('bye') or {}
		}
	})!
	h.drain_close()!
	assert read_n(mut pair.peer, 3)! == 'bye', 'on_shutdown did not write before the handshake'
}
