// vtest vflags: -prealloc
module hub

import net
import os
import strconv
import time

// The `-prealloc` connection lifecycle: a connection that closes must leave no
// heap block or arena buffer behind, so a server that churns connections keeps
// a flat RSS instead of growing with every client.
//
// Helpers are repeated here because V compiles every `_test.v` file as its own
// program.

struct ChurnPair {
mut:
	listener &net.TcpListener
	peer     &net.TcpConn
	server   &net.TcpConn
}

fn churn_pair() !ChurnPair {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut peer := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	return ChurnPair{
		listener: listener
		peer:     peer
		server:   server
	}
}

struct ChurnConn {
mut:
	conn &net.TcpConn
}

fn (c &ChurnConn) fd() int {
	return c.conn.handle
}

fn (mut c ChurnConn) close() ! {
	c.conn.close()!
}

fn (p &ChurnPair) hub_conn() ChurnConn {
	return ChurnConn{
		conn: p.server
	}
}

fn churn_echo(mut c Client, data []u8) {
	c.write(data) or {}
}

fn rss_kb() i64 {
	$if windows {
		return -1
	} $else {
		res := os.exec(['ps', '-o', 'rss=', '-p', os.getpid().str()])
		if res.exit_code != 0 {
			return -1
		}
		return strconv.parse_int(res.output.trim_space(), 10, 64) or { -1 }
	}
}

fn churn_once(mut h Hub, payload []u8) ! {
	pair := churn_pair()!
	mut p := pair
	p.listener.close()!
	p.peer.set_read_timeout(2 * time.second)
	h.attach(p.hub_conn(), Handler{
		on_data: churn_echo
	})!
	p.peer.write(payload)!
	for _ in 0 .. 5 {
		h.poll_once(time.millisecond)!
	}
	mut buf := []u8{len: payload.len}
	mut got := 0
	for got < payload.len {
		n := p.peer.read(mut buf[got..])!
		if n == 0 {
			break
		}
		got += n
	}
	if got != payload.len {
		return error('short echo: ${got} of ${payload.len}')
	}
	p.peer.close()!
	for i in 0 .. 5 {
		handled := h.poll_once(10 * time.millisecond)!
		if h.conns.len == 0 {
			break
		}
		if i == 4 {
			return error('connection did not finish, handled=${handled}')
		}
	}
}

fn test_connection_churn_keeps_rss_flat() ! {
	mut h := new()!
	defer {
		h.close()
	}
	payload := []u8{len: 4096, init: u8(120)}
	for _ in 0 .. 20 {
		scope := unsafe { prealloc_scope_begin() }
		churn_once(mut h, payload)!
		unsafe { prealloc_scope_end(scope) }
	}
	start := rss_kb()
	for _ in 0 .. 300 {
		scope := unsafe { prealloc_scope_begin() }
		churn_once(mut h, payload)!
		unsafe { prealloc_scope_end(scope) }
	}
	end := rss_kb()
	grown := end - start
	assert grown < 4 * 1024, 'connection churn grew RSS by ${grown} KB'
}

fn timer_churn_noop(mut h Hub, id u64) {
	h.remove_timer(id)
}

// test_timer_churn_keeps_the_index_on_the_heap adds and cancels enough timers
// to make the timer index grow, delete and grow again. Cancelling and firing
// mutate the index too, so those paths must keep its storage on the ordinary
// heap; an index grown inside the arena crashes the next add_timer when it
// reallocates the table.
fn test_timer_churn_keeps_the_index_on_the_heap() ! {
	mut h := new()!
	defer {
		h.close()
	}
	for i in 0 .. 512 {
		h.add_timer(u64(i + 1), 10_000, timer_churn_noop)
	}
	for i in 0 .. 64 {
		h.remove_timer(u64(i + 1))
	}
	for i in 0 .. 1024 {
		h.add_timer(u64(1000 + i), 10_000, timer_churn_noop)
	}
	assert h.timers.items.len == 1472
	assert h.timers.index_len == 1472
}

// test_fired_timer_churn_keeps_the_index_on_the_heap covers the pop path: a
// fired timer removes its index entry and reinserts the moved one, and the next
// growth of the index must still reallocate heap storage.
fn test_fired_timer_churn_keeps_the_index_on_the_heap() ! {
	mut h := new()!
	defer {
		h.close()
	}
	now := h.now()
	for i in 0 .. 512 {
		deadline := if i < 256 { now } else { now + 60_000 }
		h.add_timer(u64(i + 1), deadline, timer_churn_noop)
	}
	handled := h.poll_once(0)!
	assert handled == 256, 'expected 256 fired timers, got ${handled}'
	for i in 0 .. 1024 {
		h.add_timer(u64(1000 + i), 10_000, timer_churn_noop)
	}
	assert h.timers.items.len == 1280
	assert h.timers.index_len == 1280
}
