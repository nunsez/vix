module main

import net
import sync.stdatomic
import time
import vix
import vix.hub
import vix.plugin.sse
import vix.rt

$if !windows {
	#include <sys/resource.h>
}

// The benchmark measures the one thing the hub exists for: a broadcast to many
// long-lived connections. `subscribers` event streams are attached to one loop and
// the far end of every socket is attached to a second loop that counts the bytes
// it reads, so the delivery latency is measured at the peer and not at the
// publisher.
//
//	v -prod run benchmarks/sse.v
//
// One sample is one publish to every subscriber. The reported publish row is the
// `Hub.publish` call, which only copies, queues and wakes the loop; the delivery
// row is the time from that call to the last byte arriving at the far end, so it
// includes the fan-out itself.
const subscribers = 1000
const samples = 100

// bench_topic is the topic every stream joins.
const bench_topic = 'bench'

// bench_payload is the body of one event. It is small on purpose: the cost under
// test is the fan-out, one write per subscriber.
const bench_payload = 'tick'

// bench_settle bounds the wait for one publish to reach every subscriber.
const bench_settle = 30 * time.second

// BenchConn is a connected socket with both contracts a stream needs: the byte
// stream of `vix.Conn` and the descriptor of `hub.Conn`.
struct BenchConn {
mut:
	conn &net.TcpConn
}

// fd is the socket's own descriptor. `TcpConn.handle` is not it on the dialed
// side: `dial_tcp` fills `sock` and leaves `handle` zero, while `accept` sets
// both, so `sock.handle` is the descriptor of either end.
fn (c &BenchConn) fd() int {
	return c.conn.sock.handle
}

fn (mut c BenchConn) read(mut buf []u8) !int {
	return c.conn.read(mut buf)
}

fn (mut c BenchConn) write(data []u8) !int {
	return c.conn.write(data)
}

fn (mut c BenchConn) close() ! {
	c.conn.close()!
}

fn (mut c BenchConn) set_read_timeout(d time.Duration) {
	c.conn.set_read_timeout(d)
}

fn (mut c BenchConn) set_write_timeout(d time.Duration) {
	c.conn.set_write_timeout(d)
}

// Counters is the byte count the far end of every socket adds to. It is shared
// between the peer loop's thread and the main thread, so it is atomic.
struct Counters {
mut:
	bytes u64
}

// percentile returns the `p` quantile of a sorted slice.
fn percentile(sorted []i64, p f64) i64 {
	if sorted.len == 0 {
		return 0
	}
	mut idx := int(f64(sorted.len) * p)
	if idx >= sorted.len {
		idx = sorted.len - 1
	}
	return sorted[idx]
}

// wait_bytes spins until the far end has read `target` bytes or `deadline`
// passes. It spins instead of sleeping because a sample costs microseconds and a
// sleep would be the measurement.
fn wait_bytes(counters &Counters, target u64, deadline i64) bool {
	for {
		if stdatomic.load_u64(&counters.bytes) >= target {
			return true
		}
		if time.sys_mono_now() >= deadline {
			return false
		}
	}
}

// C.rlimit is the `struct rlimit` of `<sys/resource.h>`, declared field for field
// so the kernel can fill it in place.
struct C.rlimit {
mut:
	rlim_cur u64
	rlim_max u64
}

fn C.getrlimit(resource i32, limit &C.rlimit) i32
fn C.setrlimit(resource i32, limit &C.rlimit) i32

// rlim_infinity is `RLIM_INFINITY`, the hard limit on both gate platforms.
const rlim_infinity = u64(0xffff_ffff_ffff_ffff)

// rlimit_nofile is `RLIMIT_NOFILE`: 8 on macOS and the BSDs, 7 on Linux.
const rlimit_nofile = $if linux { 7 } $else { 8 }

// ensure_descriptors raises the soft descriptor limit to what the run needs. A
// thousand connections are two thousand descriptors and a default shell allows
// 256, which fails with an `EMFILE` that names no cause.
fn ensure_descriptors(connections int) ! {
	$if windows {
		return
	} $else {
		needed := u64(2 * connections + 64)
		mut limit := C.rlimit{}
		if C.getrlimit(rlimit_nofile, &limit) != 0 {
			return error('could not read the descriptor limit')
		}
		if limit.rlim_cur >= needed {
			return
		}
		if limit.rlim_max != rlim_infinity && limit.rlim_max < needed {
			return error('${connections} connections need ${needed} descriptors and the hard limit is ${limit.rlim_max}')
		}
		raised := C.rlimit{
			rlim_cur: needed
			rlim_max: limit.rlim_max
		}
		if C.setrlimit(rlimit_nofile, &raised) != 0 {
			return error('${connections} connections need ${needed} descriptors and the soft limit is ${limit.rlim_cur}')
		}
	}
}

fn main() {
	ensure_descriptors(subscribers) or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}
	message := vix.SSEEvent{
		data: bench_payload
	}.encode() or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}
	head_len := rt.sse_head(200, []vix.HeaderKV{}) or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}.len
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}
	addr := listener.addr() or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}
	mut servers := []&net.TcpConn{cap: subscribers}
	mut peers := []&net.TcpConn{cap: subscribers}
	for _ in 0 .. subscribers {
		mut peer := net.dial_tcp(addr.str()) or {
			eprintln('sse: ${err.msg()}')
			exit(1)
		}
		mut server := listener.accept() or {
			eprintln('sse: ${err.msg()}')
			exit(1)
		}
		peers << peer
		servers << server
	}
	listener.close() or {}
	mut stream_loop := hub.new_pool(hub.HubOpts{
		workers: 1
	}) or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}
	mut peer_loop := hub.new() or {
		eprintln('sse: ${err.msg()}')
		exit(1)
	}
	counters := &Counters{}
	for server in servers {
		sse.attach(stream_loop, BenchConn{
			conn: server
		}, topics: [bench_topic]) or {
			eprintln('sse: ${err.msg()}')
			exit(1)
		}
	}
	for peer in peers {
		peer_loop.attach(BenchConn{
			conn: peer
		}, hub.Handler{
			on_data: fn [counters] (mut c hub.Client, data []u8) {
				stdatomic.add_u64(&counters.bytes, data.len)
			}
		}) or {
			eprintln('sse: ${err.msg()}')
			exit(1)
		}
	}
	spawn fn [stream_loop] () {
		stream_loop.run() or { eprintln('sse: the stream loop stopped: ${err.msg()}') }
	}()
	spawn fn [peer_loop] () {
		peer_loop.run() or { eprintln('sse: the peer loop stopped: ${err.msg()}') }
	}()
	// The heads were written before the loop ran, so they are part of what the far
	// end reads and not part of a sample.
	mut expected := u64(subscribers) * u64(head_len)
	if !wait_bytes(counters, expected, time.sys_mono_now() + i64(bench_settle)) {
		eprintln('sse: the heads did not reach the peers')
		exit(1)
	}
	mut publish_ns := []i64{cap: samples}
	mut delivery_ns := []i64{cap: samples}
	for _ in 0 .. samples {
		expected += u64(subscribers) * u64(message.len)
		start := time.sys_mono_now()
		stream_loop.publish(bench_topic, message.bytes())
		published := time.sys_mono_now()
		if !wait_bytes(counters, expected, published + i64(bench_settle)) {
			eprintln('sse: a publish did not reach every subscriber')
			exit(1)
		}
		delivered := time.sys_mono_now()
		publish_ns << published - start
		delivery_ns << delivered - start
	}
	publish_ns.sort()
	delivery_ns.sort()
	println('subscribers: ${subscribers} streams on one loop, ${samples} publishes of ${message.len} B')
	println('publish:     p50 ${publish_ns[publish_ns.len / 2]} ns, p99 ${percentile(publish_ns, 0.99)} ns')
	println('delivery:    p50 ${f64(delivery_ns[delivery_ns.len / 2]) / 1000.0:.2f} us, p99 ${f64(percentile(delivery_ns, 0.99)) / 1000.0:.2f} us')
	println('ok: every event reached every subscriber')
}
