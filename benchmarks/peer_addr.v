module main

import net
import time

// The cost of the peer address on the request path: one `getpeername` and the
// rendered literal, against the cost of a whole request (E121). An adapter that
// asks the kernel per request pays this on top of every request; one that captures
// the address when it accepts the connection pays it once per connection.
//
//	v -prod run benchmarks/peer_addr.v

const iters = 500_000

// report prints one measurement.
fn report(label string, ns i64) {
	println('${label:-24s} ${ns:4d} ns/op')
}

fn main() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	mut dialer := net.dial_tcp('127.0.0.1:${port}')!
	mut accepted := listener.accept()!
	fd := accepted.sock.handle
	// Warm the caches the first call fills, so the loop measures the steady state.
	for _ in 0 .. 10_000 {
		net.peer_addr_from_socket_handle(fd) or {}
	}
	mut sink := 0

	mut start := time.sys_mono_now()
	for _ in 0 .. iters {
		a := net.peer_addr_from_socket_handle(fd) or { continue }
		_ = a
		sink += 1
	}
	lookup := (time.sys_mono_now() - start) / iters

	addr := net.peer_addr_from_socket_handle(fd)!
	start = time.sys_mono_now()
	for _ in 0 .. iters {
		sink += addr.str().len
	}
	render := (time.sys_mono_now() - start) / iters

	start = time.sys_mono_now()
	for _ in 0 .. iters {
		peer := net.peer_addr_from_socket_handle(fd)!
		sink += peer.str().len
	}
	both := (time.sys_mono_now() - start) / iters

	report('getpeername', lookup)
	report('addr.str()', render)
	report('lookup + str()', both)
	println('sink ${sink}')
	dialer.close() or {}
	accepted.close() or {}
	listener.close() or {}
}
