module socket_server

#include <sys/socket.h>

import hub
import net
import sync.stdatomic
import time
import vix

fn C.recv(fd i32, buf voidptr, len uint, flags i32) i32
fn C.setsockopt(fd i32, level i32, opt i32, val voidptr, len u32) i32

fn set_socket_buffer(fd int, option int, bytes int) {
	mut size := bytes
	if C.setsockopt(fd, C.SOL_SOCKET, option, &size, u32(sizeof(int))) != 0 {
		panic('setsockopt ${option} failed')
	}
}

fn test_stop_workers_closes_the_started_loops() {
	mut srv := &Server{
		opts:    Options{}.resolved()
		limits:  vix.Limits{}.resolved()
		factory: TestFactory{}
	}
	first := new_worker(srv)!
	srv.workers << first
	spawn first.run()
	second := new_worker(srv)!
	srv.workers << second
	spawn second.run()
	time.sleep(10 * time.millisecond)
	srv.stop_workers()
	assert srv.workers.len == 0, 'stopped workers must not stay in the server list'
	assert stdatomic.load_u64(&first.stopped) == 1, 'the first worker loop did not stop'
	assert stdatomic.load_u64(&second.stopped) == 1, 'the second worker loop did not stop'
}

fn test_a_partial_flush_holds_the_output_lease_until_flushed() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!.str()
	mut peer := net.dial_tcp(addr)!
	mut server := listener.accept()!
	defer {
		peer.close() or {}
		server.close() or {}
		listener.close() or {}
	}
	set_socket_buffer(server.handle, C.SO_SNDBUF, 4096)
	net.set_blocking(server.handle, false) or {}
	mut h := hub.new(hub.HubOpts{})!
	defer {
		h.unwatch(1) or {}
		h.close()
	}
	h.watch(hub.Watch{
		id:    1
		fd:    server.handle
		write: true
	})!
	mut w := make_test_worker()
	mut c := w.new_conn()
	c.id = 1
	c.fd = server.handle
	w.acquire_out(mut c)
	c.out << []u8{len: 1024 * 1024}
	done := w.flush(mut h, mut c)
	assert !done, 'a 1 MiB write fit in a 4 KiB send buffer'
	assert c.out_held, 'a partial flush released its output lease'
	assert c.sent > 0 && c.sent < c.out.len
	mut drained := []u8{len: 8192}
	net.set_blocking(peer.sock.handle, false) or {}
	deadline := time.sys_mono_now() + u64(5 * time.second)
	for c.sent < c.out.len {
		if w.flush(mut h, mut c) {
			break
		}
		n := int(C.recv(peer.sock.handle, drained.data, uint(drained.len), C.MSG_DONTWAIT))
		if n > 0 {
			continue
		}
		h.poll_once(10 * time.millisecond)!
		assert time.sys_mono_now() < deadline, 'the partial flush did not drain'
	}
	assert !c.out_held, 'a completed flush still holds its output lease'
	assert c.out.len == 0 && c.sent == 0
}

fn test_accept_backoff_grows_and_is_bounded() {
	mut delay := next_accept_backoff(0)
	assert delay == time.millisecond, 'expected the minimum backoff, got ${delay}'
	delay = next_accept_backoff(delay)
	assert delay == 2 * time.millisecond, 'expected the backoff to double, got ${delay}'
	for _ in 0 .. 10 {
		delay = next_accept_backoff(delay)
	}
	assert delay == 100 * time.millisecond, 'expected the backoff to be bounded, got ${delay}'
}
