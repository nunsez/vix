module hub

import net
import os
import time
import vix.internal.cpu

// PoolConn is the minimal hub.Conn a pool test attaches: it owns one accepted
// descriptor and closes it when the hub finishes the connection.
struct PoolConn {
mut:
	fd int
}

fn (c &PoolConn) fd() int {
	return c.fd
}

fn (mut c PoolConn) close() ! {
	os.fd_close(c.fd)
}

fn pool_pair() !(int, int) {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut peer := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	listener.close() or {}
	return peer.handle, server.handle
}

// SeenLoops records the loop pointer each posted callback received.
struct SeenLoops {
mut:
	loops []voidptr
}

fn (mut s SeenLoops) add(loop voidptr) {
	s.loops << loop
}

fn test_new_pool_rejects_negative_workers() ! {
	new_pool(HubOpts{ workers: -1 }) or {
		assert err.msg().contains('HubOpts.workers'), 'expected a workers error, got "${err.msg()}"'
		return
	}
	assert false, 'a negative worker count must be rejected'
}

fn test_new_pool_zero_workers_uses_cpus() ! {
	mut p := new_pool(HubOpts{})!
	defer {
		p.close()
	}
	assert p.workers() > 0, 'zero workers must resolve to at least one loop'
}

fn test_pool_post_rotates_over_loops() ! {
	mut p := new_pool(HubOpts{ workers: 2 })!
	defer {
		p.close()
	}
	mut seen := &SeenLoops{}
	for _ in 0 .. 2 {
		p.post(fn [seen] (mut h Hub) {
			seen.add(voidptr(&h))
		})
	}
	for loop in p.loops {
		mut l := unsafe { &Hub(loop) }
		l.poll_once(0)!
	}
	assert seen.loops.len == 2, 'expected both posted callbacks to run, got ${seen.loops.len}'
	assert seen.loops[0] != seen.loops[1], 'post must rotate over the pool loops'
}

fn test_pool_publish_reaches_every_loop() ! {
	mut p := new_pool(HubOpts{ workers: 3 })!
	defer {
		p.close()
	}
	p.publish('room', 'hello'.bytes())
	for i, loop in p.loops {
		assert loop.publishes.len == 1, 'loop ${i} did not receive the publish'
		assert loop.publishes[0].topic == 'room', 'loop ${i} got topic "${loop.publishes[0].topic}"'
		assert loop.publishes[0].data.bytestr() == 'hello', 'loop ${i} got the wrong payload'
	}
	// A publish from a pooled loop delegates to the pool, so a protocol callback
	// that calls `h.publish` still reaches subscribers on the other loops.
	mut leaf := unsafe { &Hub(p.loops[0]) }
	leaf.publish('room', 'again'.bytes())
	for i, loop in p.loops {
		assert loop.publishes.len == 2, 'loop ${i} did not receive the delegated publish'
	}
}

fn test_pool_client_ids_are_unique_across_loops() ! {
	mut p := new_pool(HubOpts{ workers: 2 })!
	defer {
		p.close()
	}
	mut peers := []int{}
	mut servers := []int{}
	for _ in 0 .. 2 {
		peer, server := pool_pair()!
		peers << peer
		servers << server
	}
	defer {
		for fd in peers {
			os.fd_close(fd)
		}
	}
	mut c1 := p.loops[0].attach(&PoolConn{ fd: servers[0] }, Handler{})!
	mut c2 := p.loops[1].attach(&PoolConn{ fd: servers[1] }, Handler{})!
	assert c1.id != c2.id, 'client ids must be unique across pool loops, both were ${c1.id}'
}

fn test_pool_run_and_stop_all_loops() ! {
	mut p := new_pool(HubOpts{ workers: 3 })!
	mut done := chan string{cap: 1}
	pool := unsafe { &Pool(p) }
	spawn fn [pool, done] () {
		mut pp := unsafe { &Pool(pool) }
		pp.run() or {
			done <- err.msg()
			return
		}
		done <- ''
	}()
	time.sleep(10 * time.millisecond)
	p.stop()
	message := <-done
	assert message == '', 'pool run returned an error: ${message}'
}

fn test_pool_poll_once_refuses_more_than_one_loop() ! {
	mut p := new_pool(HubOpts{ workers: 2 })!
	defer {
		p.close()
	}
	p.poll_once(0) or {
		assert err.msg().contains('one loop'), 'expected a one-loop error, got "${err.msg()}"'
		return
	}
	assert false, 'poll_once on a multi-loop pool must fail'
}

fn test_resize_replaces_loops_before_run() ! {
	mut pool := new_pool(HubOpts{ workers: 1 })!
	defer {
		pool.close()
	}
	assert pool.workers() == 1
	first := pool.loop_at(0) or { return error('expected loop 0') }
	pool.resize(3)!
	assert pool.workers() == 3
	second := pool.loop_at(2) or { return error('expected loop 2') }
	assert second != first, 'resize must replace the old loops'
	if _ := pool.loop_at(3) {
		return error('loop_at past the end must return none')
	}
	pool.resize(0)!
	assert pool.workers() == cpu.available_cpus()
}
