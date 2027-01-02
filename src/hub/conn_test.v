module hub

#include <sys/socket.h>

import io
import net
import time

fn C.setsockopt(fd i32, level i32, opt i32, val voidptr, len u32) i32

// set_send_buffer shrinks a socket's send buffer, so a test reaches the
// backpressure limit after a few writes instead of a few megabytes.
fn set_send_buffer(fd int, bytes int) {
	mut size := bytes
	C.setsockopt(fd, C.SOL_SOCKET, C.SO_SNDBUF, &size, u32(sizeof(int)))
}

// ConnPair is a connected TCP pair for a connection test: `server` is the side
// the hub owns and `peer` is the side the test drives.
struct ConnPair {
mut:
	listener &net.TcpListener
	peer     &net.TcpConn
	server   &net.TcpConn
}

fn conn_pair() !ConnPair {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut peer := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	return ConnPair{
		listener: listener
		peer:     peer
		server:   server
	}
}

fn (mut p ConnPair) close() {
	p.peer.close() or {}
	p.listener.close() or {}
}

// TestConn is the hub.Conn the tests attach: the server side of a socket pair,
// with the adapter's shutdown-then-close.
struct TestConn {
mut:
	conn &net.TcpConn
}

fn (c &TestConn) fd() int {
	return c.conn.handle
}

fn (mut c TestConn) close() ! {
	c.conn.close()!
}

fn (p &ConnPair) hub_conn() TestConn {
	return TestConn{
		conn: p.server
	}
}

// ConnClock is a clock a test advances itself, so the close-handshake timeout is
// driven without a real sleep.
struct ConnClock {
mut:
	ns i64
}

fn test_write_from_another_thread_is_delivered() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	done := chan bool{cap: 1}
	spawn fn [c, done] () {
		c.write('hello from a thread'.bytes()) or {
			done <- false
			return
		}
		done <- true
	}()
	written := <-done
	assert written, 'the writer thread failed'
	h.poll_once(2 * time.second)!
	pair.peer.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 64}
	n := pair.peer.read(mut buf)!
	assert buf[..n].bytestr() == 'hello from a thread', 'expected the queued bytes, got "${buf[..n].bytestr()}"'
}

fn test_partial_write_completes_on_writable_events() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	payload := []u8{len: 1 << 20, init: u8(97)}
	payload_len := payload.len
	peer := pair.peer
	peer.set_read_timeout(5 * time.second)
	mut received := chan []u8{cap: 1}
	spawn fn [peer, payload_len, received] () {
		mut buf := []u8{len: 16384}
		mut out := []u8{cap: payload_len}
		for out.len < payload_len {
			n := peer.read(mut buf) or { break }
			if n == 0 {
				break
			}
			out << buf[..n]
		}
		received <- out
	}()
	c.write(payload)!
	mut result := []u8{}
	start := time.now()
	for result.len < payload.len && time.now() - start < 10 * time.second {
		h.poll_once(10 * time.millisecond)!
		if received.try_pop(mut result) == .success {
			break
		}
	}
	assert result.len == payload.len, 'expected ${payload.len} bytes, got ${result.len}'
	assert result[0] == 97 && result[result.len - 1] == 97, 'expected the payload bytes in order'
}

fn test_loop_write_parts_flushes_and_clears_in_one_turn() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	c.write_loop_parts('head'.bytes(), 'body'.bytes())!
	h.poll_once(2 * time.second)!
	pair.peer.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 32}
	n := pair.peer.read(mut buf)!
	assert buf[..n].bytestr() == 'headbody', 'expected headbody, got "${buf[..n].bytestr()}"'
	assert c.loop_out.len == 0 && c.loop_out_off == 0, 'expected the loop output buffer to be cleared'
	assert c.loop_writes.len == 0 && c.loop_writes_off == 0, 'expected the loop write items to be cleared'
}

fn test_loop_write_parts_partial_flush_keeps_remaining_item() ! {
	mut h := new(max_pending_bytes: 1 << 20, max_pending: 16)!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	set_send_buffer(pair.server.handle, 4096)
	payload := []u8{len: 256 * 1024, init: u8(98)}
	c.write_loop_parts('x'.bytes(), payload)!
	h.poll_once(10 * time.millisecond)!
	assert c.loop_out.len - c.loop_out_off > 0, 'expected the first send to be partial'
	assert c.loop_writes.len - c.loop_writes_off == 1, 'expected the partial write to keep one item'
	peer := pair.peer
	peer.set_read_timeout(5 * time.second)
	expected_len := payload.len + 1
	mut received := chan []u8{cap: 1}
	spawn fn [peer, expected_len, received] () {
		mut buf := []u8{len: 16384}
		mut out := []u8{cap: expected_len}
		for out.len < expected_len {
			n := peer.read(mut buf) or { break }
			if n == 0 {
				break
			}
			out << buf[..n]
		}
		received <- out
	}()
	mut result := []u8{}
	start := time.now()
	for result.len < payload.len + 1 && time.now() - start < 10 * time.second {
		h.poll_once(10 * time.millisecond)!
		if received.try_pop(mut result) == .success {
			break
		}
	}
	assert result.len == payload.len + 1, 'expected ${payload.len + 1} bytes, got ${result.len}'
	assert result[0] == `x` && result[1] == 98 && result[result.len - 1] == 98
	assert c.loop_out.len == 0 && c.loop_out_off == 0, 'expected the loop output buffer to be cleared'
	assert c.loop_writes.len == 0 && c.loop_writes_off == 0, 'expected the loop write items to be cleared'
}

fn test_loop_write_parts_item_limit_closes_a_connection() ! {
	mut h := new(max_pending_bytes: 1 << 20, max_pending: 2)!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	c.write_loop_parts('a'.bytes(), 'one'.bytes())!
	c.write_loop_parts('b'.bytes(), 'two'.bytes())!
	mut refused := false
	c.write_loop_parts('c'.bytes(), 'three'.bytes()) or { refused = true }
	assert refused, 'expected the loop item limit to refuse a third queued write'
	assert c.state() == .closed, 'expected the over-limit connection to be marked closed'
}

fn test_a_slow_reader_is_closed_at_the_limit() ! {
	mut h := new(max_pending_bytes: 32 * 1024, max_pending: 64)!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	set_send_buffer(pair.server.handle, 4096)
	chunk := []u8{len: 8 * 1024, init: u8(120)}
	mut refused := false
	for _ in 0 .. 64 {
		h.poll_once(1 * time.millisecond)!
		c.write(chunk) or {
			refused = true
			break
		}
	}
	assert refused, 'expected the output limit to refuse a write to a peer that never reads'
	for _ in 0 .. 100 {
		h.poll_once(10 * time.millisecond)!
		if h.conns.len == 0 {
			break
		}
	}
	assert h.conns.len == 0, 'expected the over-limit connection to be closed'
}

fn test_the_item_limit_closes_a_connection() ! {
	mut h := new(max_pending_bytes: 1 << 20, max_pending: 2)!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	c.write('one'.bytes())!
	c.write('two'.bytes())!
	mut refused := false
	c.write('three'.bytes()) or { refused = true }
	assert refused, 'expected the item limit to refuse a third queued write'
	assert c.state() == .closed, 'expected the over-limit connection to be marked closed'
}

fn test_close_handshake_waits_for_the_peer() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	c.close()
	h.poll_once(100 * time.millisecond)!
	pair.peer.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 16}
	pair.peer.read(mut buf) or {
		assert err is io.Eof, 'expected the peer to see the shutdown, got "${err.msg()}"'
	}
	assert h.conns.len == 1, 'expected the connection to wait for the peer, got ${h.conns.len}'
	pair.peer.close()!
	for _ in 0 .. 100 {
		h.poll_once(10 * time.millisecond)!
		if h.conns.len == 0 {
			break
		}
	}
	assert h.conns.len == 0, 'expected the peer close to release the connection'
}

fn test_close_timeout_closes_without_the_peer() ! {
	mut clock := &ConnClock{
		ns: 1_000_000_000
	}
	mut h := new(
		now:           fn [clock] () i64 {
			return clock.ns
		}
		close_timeout: 50 * time.millisecond
	)!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	c.close()
	h.poll_once(10 * time.millisecond)!
	assert h.conns.len == 1, 'expected the connection to wait for the peer, got ${h.conns.len}'
	clock.ns = 1_050_000_000
	h.poll_once(0)!
	assert h.conns.len == 0, 'expected the close timeout to release the connection'
}

fn test_a_peer_close_releases_the_buffer() ! {
	mut h := new(read_buffer: 1024)!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	h.add_conn(pair.hub_conn())!
	pair.peer.close()!
	h.poll_once(2 * time.second)!
	assert h.conns.len == 0, 'expected the peer close to release the connection'
	assert h.free_bufs.len == 1, 'expected the read buffer in the free list, got ${h.free_bufs.len}'
	assert h.free_bufs[0].len == 1024, 'expected a 1024-byte buffer, got ${h.free_bufs[0].len}'
}

fn test_the_free_buffer_list_is_bounded() ! {
	mut h := new(read_buffer: 8)!
	defer {
		h.close()
	}
	for _ in 0 .. hub_free_bufs + 3 {
		h.release_buffer([]u8{len: 8})
	}
	assert h.free_bufs.len == hub_free_bufs, 'expected ${hub_free_bufs} free buffers, got ${h.free_bufs.len}'
}

fn test_a_new_connection_reuses_a_freed_buffer() ! {
	mut h := new(read_buffer: 1024)!
	defer {
		h.close()
	}
	mut one := conn_pair()!
	defer {
		one.close()
	}
	first := h.add_conn(one.hub_conn())!
	first_buf := first.read_buf.data
	one.peer.close()!
	h.poll_once(2 * time.second)!
	mut two := conn_pair()!
	defer {
		two.close()
	}
	second := h.add_conn(two.hub_conn())!
	assert second.read_buf.data == first_buf, 'expected the freed buffer to be reused'
}

fn test_repeated_writes_collapse_into_one_wake() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	c.write('a'.bytes())!
	c.write('b'.bytes())!
	c.write('c'.bytes())!
	assert h.wake_ids.len == 1, 'expected three writes to name the connection once, got ${h.wake_ids.len}'
}

fn test_the_output_buffer_is_reused_after_a_drain() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	pair.peer.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 16}
	c.write('one'.bytes())!
	h.poll_once(2 * time.second)!
	mut n := pair.peer.read(mut buf)!
	assert buf[..n].bytestr() == 'one', 'expected one, got "${buf[..n].bytestr()}"'
	first := c.out.data
	c.write('two'.bytes())!
	h.poll_once(2 * time.second)!
	n = pair.peer.read(mut buf)!
	assert buf[..n].bytestr() == 'two', 'expected two, got "${buf[..n].bytestr()}"'
	assert c.out.data == first, 'expected the output buffer to be reused'
}

fn test_write_owned_copies_the_data() ! {
	mut h := new()!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	c := h.add_conn(pair.hub_conn())!
	mut data := 'owned'.bytes()
	c.write_owned(data)!
	data[0] = `x`
	h.poll_once(2 * time.second)!
	pair.peer.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 16}
	n := pair.peer.read(mut buf)!
	assert buf[..n].bytestr() == 'owned', 'expected the bytes copied at write time, got "${buf[..n].bytestr()}"'
}

@[heap]
struct CloseSink {
mut:
	n int
}

fn (mut s CloseSink) bump() {
	s.n++
}

// test_on_conn_close_runs_after_conn_close checks the transport cleanup hook the
// hub calls once the descriptor is closed, which a no-GC transport uses to free
// its connection handle.
fn test_on_conn_close_runs_after_conn_close() ! {
	sink := &CloseSink{}
	mut h := new(HubOpts{
		on_conn_close: fn [sink] (conn Conn) {
			_ = conn
			sink.bump()
		}
	})!
	defer {
		h.close()
	}
	mut pair := conn_pair()!
	defer {
		pair.close()
	}
	h.attach(pair.hub_conn(), Handler{})!
	h.close()
	assert sink.n == 1, 'expected on_conn_close once, got ${sink.n}'
}
