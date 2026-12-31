module hub

import net
import os
import sync.stdatomic
import time

// LoopBenchConn is the minimal hub.Conn for the loop-write benchmark: the
// descriptor is never written to, only attached to a Client.
struct LoopBenchConn {
mut:
	fd int
}

fn (c &LoopBenchConn) fd() int {
	return c.fd
}

fn (mut c LoopBenchConn) close() ! {
	os.fd_close(c.fd)
}

// test_loop_write_parts_bench measures the loop-owned append path for one and
// sixteen frames per turn. The buffers are cleared between turns without a
// send, so the number is the per-frame bookkeeping and copy cost, not a socket
// syscall. It is gated behind VIX_BENCH so a plain `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test hub/conn_bench_test.v
fn test_loop_write_parts_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut h := new(max_pending_bytes: 1 << 30, max_pending: 1 << 20) or { panic(err) }
	defer {
		h.close()
	}
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := listener.addr() or { panic(err) }
	mut peer := net.dial_tcp(addr.str()) or { panic(err) }
	mut server := listener.accept() or { panic(err) }
	defer {
		peer.close() or {}
		listener.close() or {}
	}
	mut c := h.add_conn(&LoopBenchConn{
		fd: server.handle
	}) or { panic(err) }
	head := 'head'.bytes()
	payload := []u8{len: 60, init: u8(97)}
	for pass in 0 .. 2 {
		for frames in [1, 16] {
			iters := 20_000 / frames
			for _ in 0 .. 100 {
				for _ in 0 .. frames {
					c.write_loop_parts(head, payload) or { panic(err) }
				}
				c.loop_out.clear()
				c.loop_writes.clear()
				stdatomic.store_u64(&c.loop_pending, 0)
				stdatomic.store_u64(&c.loop_items, 0)
				c.loop_queued = false
				h.loop_dirty.clear()
			}
			start := time.sys_mono_now()
			for _ in 0 .. iters {
				for _ in 0 .. frames {
					c.write_loop_parts(head, payload) or { panic(err) }
				}
				c.loop_out.clear()
				c.loop_writes.clear()
				stdatomic.store_u64(&c.loop_pending, 0)
				stdatomic.store_u64(&c.loop_items, 0)
				c.loop_queued = false
				h.loop_dirty.clear()
			}
			ns := f64(time.sys_mono_now() - start) / f64(iters * frames)
			if pass == 1 {
				println('loop write parts ${frames} frames/turn: ${ns:.1f} ns/frame')
			}
		}
	}
}
