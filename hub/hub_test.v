module hub

import net
import os
import time

// Sink records what a callback saw, so a test can assert on it after poll_once
// returned. A closure captures the pointer, and a mut method mutates the target.
struct Sink {
mut:
	bytes []u8
	ids   []u64
}

fn (mut s Sink) add_bytes(data []u8) {
	s.bytes << data
}

fn (mut s Sink) add_id(id u64) {
	s.ids << id
}

// Clock is a clock a test advances itself, so a timer is driven without a real
// sleep.
struct Clock {
mut:
	ns i64
}

fn (mut c Clock) set(ns i64) {
	c.ns = ns
}

// Pair is a connected TCP pair: `server` is the side a watch owns and `client`
// is the peer the test writes to.
struct Pair {
mut:
	listener &net.TcpListener
	client   &net.TcpConn
	server   &net.TcpConn
}

fn tcp_pair() !Pair {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut client := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	return Pair{
		listener: listener
		client:   client
		server:   server
	}
}

fn (mut p Pair) close() {
	p.client.close() or {}
	p.server.close() or {}
	p.listener.close() or {}
}

fn test_poll_once_delivers_socket_bytes() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	server := pair.server
	mut sink := &Sink{}
	h.watch(Watch{
		id:      1
		fd:      server.handle
		read:    true
		on_read: fn [server, sink] (mut h Hub, id u64) {
			mut buf := []u8{len: 16}
			n := server.read(mut buf) or { return }
			sink.add_bytes(buf[..n])
		}
	})!
	pair.client.write_string('ping')!
	handled := h.poll_once(2 * time.second)!
	assert handled == 1, 'expected one readiness event, got ${handled}'
	assert sink.bytes.bytestr() == 'ping', 'expected the socket bytes, got ${sink.bytes.bytestr()}'
	h.unwatch(1)!
}

fn test_poll_once_handles_two_descriptors() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut one := tcp_pair()!
	defer {
		one.close()
	}
	mut two := tcp_pair()!
	defer {
		two.close()
	}
	mut sink := &Sink{}
	one_server := one.server
	two_server := two.server
	h.watch(Watch{
		id:      1
		fd:      one_server.handle
		read:    true
		on_read: fn [one_server, sink] (mut h Hub, id u64) {
			mut buf := []u8{len: 16}
			n := one_server.read(mut buf) or { return }
			sink.add_bytes(buf[..n])
		}
	})!
	h.watch(Watch{
		id:      2
		fd:      two_server.handle
		read:    true
		on_read: fn [two_server, sink] (mut h Hub, id u64) {
			mut buf := []u8{len: 16}
			n := two_server.read(mut buf) or { return }
			sink.add_bytes(buf[..n])
		}
	})!
	one.client.write_string('a')!
	two.client.write_string('b')!
	// The two loopback segments may reach the two sockets in different turns,
	// so the test drives turns until both have been read, bounded by a deadline.
	start := time.now()
	mut handled := 0
	for handled < 2 && time.now() - start < 5 * time.second {
		handled += h.poll_once(100 * time.millisecond)!
	}
	assert handled == 2, 'expected two readiness events, got ${handled}'
	assert sink.bytes.len == 2, 'expected both watches to run, got ${sink.bytes.len}'
}

fn test_unwatch_inside_callback() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	h.watch(Watch{
		id:      1
		fd:      pair.server.handle
		read:    true
		on_read: fn (mut h Hub, id u64) {
			h.unwatch(id) or {}
		}
	})!
	pair.client.write_string('x')!
	handled := h.poll_once(2 * time.second)!
	assert handled == 1, 'expected one readiness event, got ${handled}'
	assert h.watches.len == 0, 'expected the watch removed, got ${h.watches.len}'
	assert h.ids.len == 0, 'expected the id removed, got ${h.ids.len}'
}

fn test_watch_rejects_a_duplicate_registration() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	fd := pair.server.handle
	h.watch(Watch{
		id:   1
		fd:   fd
		read: true
	})!
	mut duplicate_id := false
	h.watch(Watch{
		id:   1
		fd:   fd
		read: true
	}) or { duplicate_id = true }
	assert duplicate_id, 'expected a duplicate registration id to be refused'
	mut duplicate_fd := false
	h.watch(Watch{
		id:   2
		fd:   fd
		read: true
	}) or { duplicate_fd = true }
	assert duplicate_fd, 'expected an already-watched descriptor to be refused'
}

fn test_timer_fires_on_injected_clock() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(7, 1_050_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	mut handled := h.poll_once(1 * time.millisecond)!
	assert handled == 0, 'expected no event before the deadline, got ${handled}'
	assert sink.ids.len == 0, 'expected the timer not to fire early, got ${sink.ids}'
	clock.set(1_050_000_000)
	handled = h.poll_once(0)!
	assert handled == 1, 'expected the due timer to fire, got ${handled}'
	assert sink.ids == [u64(7)], 'expected timer 7, got ${sink.ids}'
}

fn test_timer_waits_for_a_sub_millisecond_deadline() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(7, 1_000_200_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	left := h.wait_ns(0)
	assert left == 200_000, 'expected the 200 us remainder, got ${left}'
	clock.ns = 1_000_199_999
	assert h.poll_once(0)! == 0, 'expected no fire 1 ns before the deadline'
	assert sink.ids.len == 0, 'expected the timer not to fire early, got ${sink.ids}'
	clock.ns = 1_000_200_000
	assert h.poll_once(0)! == 1, 'expected the timer at its nanosecond deadline'
	assert sink.ids == [u64(7)], 'expected timer 7, got ${sink.ids}'
}

fn test_a_timer_added_by_a_callback_fires_next_turn() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(1, 1_000_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
		h.add_timer(2, 1_000_000_000, fn [sink] (mut h Hub, id u64) {
			sink.add_id(id)
		})
	})
	assert h.poll_once(0)! == 1, 'expected only the first due timer in the first turn'
	assert sink.ids == [u64(1)], 'expected only timer 1, got ${sink.ids}'
	assert h.poll_once(0)! == 1, 'expected the added timer in the next turn'
	assert sink.ids == [u64(1), u64(2)], 'expected timer 2 next, got ${sink.ids}'
}

fn test_a_callback_can_cancel_another_due_timer() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(1, 1_000_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
		h.remove_timer(2)
	})
	h.add_timer(2, 1_000_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	assert h.poll_once(0)! == 1, 'expected only timer 1 to fire'
	assert sink.ids == [u64(1)], 'expected timer 2 to be cancelled, got ${sink.ids}'
}

fn test_a_timer_added_earlier_in_a_callback_waits_for_the_next_turn() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(1, 1_000_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
		h.add_timer(2, 999_999_999, fn [sink] (mut h Hub, id u64) {
			sink.add_id(id)
		})
	})
	assert h.poll_once(0)! == 1, 'expected the callback timer to wait for the next turn'
	assert sink.ids == [u64(1)], 'expected only timer 1, got ${sink.ids}'
	assert h.poll_once(0)! == 1, 'expected the callback timer in the next turn'
	assert sink.ids == [u64(1), u64(2)], 'expected timer 2 next, got ${sink.ids}'
}

fn test_a_removed_timer_does_not_fire() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(7, 1_050_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	h.remove_timer(7)
	clock.set(1_050_000_000)
	handled := h.poll_once(1 * time.millisecond)!
	assert handled == 0, 'expected no timer after cancellation, got ${handled}'
	assert sink.ids.len == 0, 'expected the cancelled timer not to run, got ${sink.ids}'
}

fn timer_index_noop(mut _ Hub, _ u64) {}

fn test_timer_index_does_not_grow_with_unique_id_churn() ! {
	mut h := new()!
	defer {
		h.close()
	}
	for i in 0 .. 64 {
		h.add_timer(u64(i + 1), 60_000_000_000, timer_index_noop)
	}
	for i in 0 .. 5000 {
		id := u64(1000 + i)
		h.add_timer(id, 60_000_000_000, timer_index_noop)
		h.remove_timer(id)
	}
	assert h.timers.index_len == 64
	assert h.timers.vals.len <= 256, 'timer index grew to ${h.timers.vals.len} slots for 64 live timers'
}

fn test_replacing_a_timer_keeps_the_new_deadline() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(7, 1_020_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	h.add_timer(7, 1_050_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	assert h.timers.index_len == 1
	clock.set(1_020_000_000)
	assert h.poll_once(0)! == 0
	assert sink.ids.len == 0, 'expected the replaced timer not to fire at its old deadline, got ${sink.ids}'
	clock.set(1_050_000_000)
	assert h.poll_once(0)! == 1
	assert sink.ids == [u64(7)]
}

fn test_removing_a_middle_timer_preserves_the_heap() ! {
	mut clock := &Clock{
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
	mut sink := &Sink{}
	h.add_timer(1, 1_020_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	h.add_timer(2, 1_010_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	h.add_timer(3, 1_030_000_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	h.remove_timer(2)
	clock.set(1_020_000_000)
	assert h.poll_once(0)! == 1
	assert sink.ids == [u64(1)]
	clock.set(1_030_000_000)
	assert h.poll_once(0)! == 1
	assert sink.ids == [u64(1), u64(3)]
}

fn test_poll_once_returns_after_the_timeout() ! {
	mut h := new()!
	defer {
		h.close()
	}
	start := time.now()
	handled := h.poll_once(20 * time.millisecond)!
	elapsed := time.now() - start
	assert handled == 0, 'expected no event on an empty hub, got ${handled}'
	assert elapsed >= 15 * time.millisecond, 'expected a wait of at least 15 ms, got ${elapsed}'
	assert elapsed < 2 * time.second, 'expected the wait to be bounded, got ${elapsed}'
}

fn test_wake_loop_coalesces_writes_until_drained() ! {
	mut h := new()!
	defer {
		h.close()
	}
	h.wake_loop()
	h.wake_loop()
	h.wake_loop()
	mut buf := [16]u8{}
	mut n := C.read(h.wake_read, &buf[0], 16)
	assert n == 1, 'expected one coalesced wake byte, got ${n}'
	h.drain_wake()
	h.wake_loop()
	n = C.read(h.wake_read, &buf[0], 16)
	assert n == 1, 'expected a wake after the drain, got ${n}'
}

fn test_wake_pipe_drains_to_empty() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut payload := []u8{len: 4096, init: u8(119)}
	os.fd_write(h.wake_write, payload.bytestr())
	handled := h.poll_once(0)!
	assert handled == 0, 'a wake is not a handled event, got ${handled}'
	_, left := os.fd_read(h.wake_read, 16)
	assert left <= 0, 'expected the wake pipe drained, got ${left} bytes'
}

fn test_stop_wakes_the_loop() ! {
	mut h := new()!
	defer {
		h.close()
	}
	done := chan bool{cap: 1}
	spawn fn [h, done] () {
		h.run() or {}
		done <- true
	}()
	h.stop()
	_ := <-done
}
