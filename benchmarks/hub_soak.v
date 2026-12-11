module main

import net
import os
import strconv
import sync.stdatomic
import time
import vix.hub

$if macos {
	#include <libproc.h>
}

$if !windows {
	#include <sys/resource.h>
}

// The soak runs the shape phase 9 exists for: `--connections` long-lived hub
// connections, all subscribed to one topic, and a broadcast at a fixed rate for
// `--seconds`. It records the resident set, the publish latency, the delivery
// rate the peers actually saw and the CPU time of both loops, because a hub
// regression is invisible in a request benchmark.
//
//	v -prod run benchmarks/hub_soak.v -- --seconds 60
//	v -prod run benchmarks/hub_soak.v -- --connections 1000 --seconds 10 --rate 5
//
// The peer end of every socket is attached to a second hub whose handler counts
// the bytes it reads, so the delivery rate is measured on the far end and not the
// rate the publisher asked for. Each loop runs on its own thread and the
// publisher runs on the main thread, so a CPU row is that thread's own time.
//
// `publish` is asynchronous: it copies the bytes, queues them and wakes the loop.
// The latency reported here is therefore the publisher's wait — the enqueue path —
// not the delivery, which the byte count covers instead.
const default_connections = 10_000
const default_seconds = 60

// default_rate is publishes per second. At ten thousand subscribers one loop
// fans out ten thousand writes per publish, so the default is the rate it can
// hold for a minute without a backlog: two publishes a second is twenty thousand
// events a second at about half a core (E163). A higher rate does not fail
// outright — the queues absorb it — but the resident set then measures the
// backlog instead of the connections.
const default_rate = 2

// soak_payload_len is the size of one published message. It is tiny on purpose:
// the cost under test is the fan-out, one write per subscriber, and a byte count
// that dwarfs the connection's own memory would make the resident-set row a
// measure of the allocator's arena instead of the hub's connections.
const soak_payload_len = 8

// soak_topic is the topic every connection subscribes to.
const soak_topic = 'soak'

// soak_settle bounds the wait for the last publish to reach every peer after the
// publishing phase ends.
const soak_settle = 30 * time.second

// soak_warmup_seconds is the length of the publishing phase that runs before the
// measured one. The resident set is gated on a plateau, so the heap has to reach
// its steady state before the first sample is taken.
const soak_warmup_seconds = 5

// soak_rss_growth_kb is how much the resident set may grow in the second half of
// the run. The first half pays for the allocator's arena — the fan-out allocates
// one message per subscriber and the freed blocks stay in the arena — so the gate
// is the plateau, and a hub that kept its queues or its messages would still be
// climbing in the second half.
const soak_rss_growth_kb = 8 * 1024

// soak_gate_seconds is the shortest run the resident-set gate applies to. The
// arena needs about two and a half minutes to stop growing at this allocation
// rate, so a shorter run has no second half that could be flat: it reports the
// samples and gates only the delivery.
const soak_gate_seconds = 300

// Args is the command line of the benchmark.
struct Args {
mut:
	connections int = default_connections
	seconds     int = default_seconds
	rate        int = default_rate
}

// Counters is the peer-side tally. It is reached through `Client.data`, the slot
// a handler keeps its own state in, and written from the loop thread with an
// atomic because the publisher reads it while the run is still going.
struct Counters {
mut:
	bytes u64
}

// LoopStats is what one loop thread reports when `run` returns: its own CPU time
// and the error, if any. It is written once, before the thread signals `done`.
struct LoopStats {
mut:
	cpu_ns i64
	err    string
}

// SoakConn is the descriptor the benchmark hands to a hub. It is the smallest
// `hub.Conn` there is, so the per-connection cost the report measures is the
// hub's own and not a socket object's.
struct SoakConn {
	conn &net.TcpConn
}

// fd is the socket's own descriptor. `TcpConn.handle` is not it: `dial_tcp` fills
// `sock` and leaves `handle` zero, and only `accept` sets it, so the descriptor a
// peer end is watched by is `sock.handle` on both sides.
fn (c &SoakConn) fd() int {
	return c.conn.sock.handle
}

fn (mut c SoakConn) close() ! {
	c.conn.close()!
}

// join_soak_topic is the subscriber handler: every connection joins the one topic
// before the loop watches it, so no publish can miss it.
fn join_soak_topic(mut c hub.Client) {
	c.subscribe(soak_topic) or {}
}

// count_delivered is the peer handler: it counts the bytes it reads, so the
// report has a delivery rate measured on the far end of the socket.
fn count_delivered(mut c hub.Client, data []u8) {
	unsafe {
		counters := &Counters(c.data)
		stdatomic.add_u64(&counters.bytes, data.len)
	}
}

fn main() {
	args := parse_args() or {
		eprintln('hub_soak: ${err}')
		exit(2)
	}
	run(args) or {
		eprintln('hub_soak: ${err}')
		exit(1)
	}
}

fn parse_args() !Args {
	mut args := Args{}
	for i, arg in os.args {
		if i + 1 >= os.args.len {
			continue
		}
		value := os.args[i + 1]
		match arg {
			'--connections' { args.connections = parse_count(arg, value)! }
			'--seconds' { args.seconds = parse_count(arg, value)! }
			'--rate' { args.rate = parse_count(arg, value)! }
			else {}
		}
	}
	if args.connections <= 0 || args.seconds <= 0 || args.rate <= 0 {
		return error('--connections, --seconds and --rate must be positive')
	}
	return args
}

fn parse_count(flag string, value string) !int {
	n := strconv.parse_int(value, 10, 32) or {
		return error('${flag} expects a number, got "${value}"')
	}
	return n
}

fn run(args Args) ! {
	ensure_descriptors(args.connections)!
	mut server_hub := hub.new(hub.HubOpts{})!
	mut drain_hub := hub.new(hub.HubOpts{})!
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	pid := os.getpid()
	base_rss := rss_kb(pid)

	// The sockets exist before either hub sees them, so the resident set can be
	// sampled between the two attachment passes and the cost of a subscriber is
	// separated from the cost of a peer.
	mut server_conns := []&net.TcpConn{cap: args.connections}
	mut peer_conns := []&net.TcpConn{cap: args.connections}
	for _ in 0 .. args.connections {
		mut peer := net.dial_tcp(addr.str()) or {
			return error('dial failed after ${peer_conns.len} of ${args.connections} connections: ${err}')
		}
		mut server := listener.accept() or {
			return error('accept failed after ${server_conns.len} of ${args.connections} connections: ${err}')
		}
		peer_conns << peer
		server_conns << server
	}
	listener.close()!
	sockets_rss := rss_kb(pid)
	for conn in server_conns {
		server_hub.attach(&SoakConn{
			conn: conn
		}, hub.Handler{
			on_open: join_soak_topic
		})!
	}
	subscribed_rss := rss_kb(pid)
	counters := &Counters{}
	for conn in peer_conns {
		mut c := drain_hub.attach(&SoakConn{
			conn: conn
		}, hub.Handler{
			on_data: count_delivered
		})!
		// The slot is filled before either loop starts, so the handler reads a
		// value published by the thread that created it.
		c.data = voidptr(counters)
	}
	loaded_rss := rss_kb(pid)

	// The loops own their threads from here: `run` closes the connections and the
	// backend when it returns, so the only thing this thread does is publish.
	mut server_stats := &LoopStats{}
	mut drain_stats := &LoopStats{}
	server_done := chan bool{cap: 1}
	drain_done := chan bool{cap: 1}
	spawn fn [server_hub, mut server_stats, server_done] () {
		start := thread_cpu_ns()
		server_hub.run() or { server_stats.err = err.msg() }
		server_stats.cpu_ns = thread_cpu_ns() - start
		server_done <- true
	}()
	spawn fn [drain_hub, mut drain_stats, drain_done] () {
		start := thread_cpu_ns()
		drain_hub.run() or { drain_stats.err = err.msg() }
		drain_stats.cpu_ns = thread_cpu_ns() - start
		drain_done <- true
	}()

	payload := []u8{len: soak_payload_len, init: `x`}
	total := args.rate * args.seconds
	expected := u64(total) * u64(args.connections) * u64(soak_payload_len)
	rss_every := if args.rate / 2 > 0 { args.rate / 2 } else { 1 }
	mut latencies := []i64{cap: total}
	mut rss_samples := []i64{cap: total / rss_every + 1}
	period := time.Duration(i64(time.second) / i64(args.rate))

	// The run is measured after a warmup of the same shape, because the resident
	// set is gated on a plateau: the allocator and the collector have to reach
	// their steady state before the first sample, or the gate measures the heap
	// ramping up instead of the process growing.
	warmup := args.rate * soak_warmup_seconds
	warmup_start := time.sys_mono_now()
	for i in 0 .. warmup {
		wait_until(warmup_start + u64(period) * u64(i))
		server_hub.publish(soak_topic, payload)
	}
	if !wait_delivered(counters, u64(warmup) * u64(args.connections) * u64(soak_payload_len), time.sys_mono_now() + u64(soak_settle)) {
		return error('the warmup did not reach the peers within ${soak_settle}')
	}
	stdatomic.store_u64(&counters.bytes, 0)

	start := time.sys_mono_now()
	for i in 0 .. total {
		wait_until(start + u64(period) * u64(i))
		before := time.sys_mono_now()
		server_hub.publish(soak_topic, payload)
		latencies << i64(time.sys_mono_now() - before)
		if i % rss_every == 0 {
			rss_samples << rss_kb(pid)
		}
	}
	// The phase lasts `total` periods, not `total - 1` intervals: the rate is the
	// publishes over the time the run was scheduled to take.
	wait_until(start + u64(period) * u64(total))
	publish_elapsed := time.sys_mono_now() - start

	// The publisher returns before the loop has written anything, so the run is
	// over when the peers have read the last message, not when the last publish
	// returned.
	_ := wait_delivered(counters, expected, time.sys_mono_now() + u64(soak_settle))
	delivered := stdatomic.load_u64(&counters.bytes)
	elapsed := time.sys_mono_now() - start
	rss_samples << rss_kb(pid)

	// The subscriber side stops first, so it is the side that sends the first FIN
	// and the ten thousand peer sockets skip TIME_WAIT: an ephemeral port held for
	// the kernel's timeout is what would make the next run fail to dial.
	server_hub.stop()
	_ := <-server_done
	drain_hub.stop()
	_ := <-drain_done
	if server_stats.err != '' {
		return error('the subscriber loop failed: ${server_stats.err}')
	}
	if drain_stats.err != '' {
		return error('the peer loop failed: ${drain_stats.err}')
	}

	latencies.sort()
	events := delivered / u64(soak_payload_len)
	report(Report{
		args:            args
		base_rss:        base_rss
		sockets_rss:     sockets_rss
		subscribed_rss:  subscribed_rss
		loaded_rss:      loaded_rss
		rss_samples:     rss_samples
		publishes:       total
		publish_elapsed: publish_elapsed
		elapsed:         elapsed
		delivered:       delivered
		events:          events
		expected:        expected
		p50_ns:          percentile(latencies, 0.5)
		p99_ns:          percentile(latencies, 0.99)
		server_cpu_ns:   server_stats.cpu_ns
		drain_cpu_ns:    drain_stats.cpu_ns
	})
}

// Report is everything the run measured, so the printing and the gate read the
// same numbers.
struct Report {
	args            Args
	base_rss        i64
	sockets_rss     i64
	subscribed_rss  i64
	loaded_rss      i64
	rss_samples     []i64
	publishes       int
	publish_elapsed u64
	elapsed         u64
	delivered       u64
	events          u64
	expected        u64
	p50_ns          i64
	p99_ns          i64
	server_cpu_ns   i64
	drain_cpu_ns    i64
}

fn report(r Report) {
	println('connections: ${r.args.connections} subscribers and ${r.args.connections} peers')
	println('rate:        ${r.args.rate}/s for ${r.args.seconds} s, ${soak_payload_len} B per message')
	println('rss:         ${r.base_rss} KB before the sockets')
	println('             ${r.sockets_rss} KB with ${r.args.connections} socket pairs (+${per_conn(r.sockets_rss - r.base_rss, r.args.connections)} B each)')
	println('             ${r.subscribed_rss} KB with the subscribers attached (+${per_conn(r.subscribed_rss - r.sockets_rss, r.args.connections)} B each)')
	println('             ${r.loaded_rss} KB with the peers attached (+${per_conn(r.loaded_rss - r.base_rss, 2 * r.args.connections)} B per connection)')
	println('publishes:   ${r.publishes} in ${ms(r.publish_elapsed)} ms (${rate(u64(r.publishes), r.publish_elapsed):.1f}/s)')
	println('latency:     p50 ${f64(r.p50_ns) / 1000.0:.2f} us, p99 ${f64(r.p99_ns) / 1000.0:.2f} us')
	println('delivered:   ${r.delivered} B, ${r.events} events in ${ms(r.elapsed)} ms (${rate(r.events, r.elapsed):.0f} events/s, ${rate(r.delivered, r.elapsed) / 1024.0 / 1024.0:.2f} MB/s)')
	println('loop cpu:    subscribers ${cpu(r.server_cpu_ns, r.elapsed):.1f}%, peers ${cpu(r.drain_cpu_ns, r.elapsed):.1f}%, both ${cpu(r.server_cpu_ns + r.drain_cpu_ns, r.elapsed):.1f}% of one core')
	first := r.rss_samples[0]
	mut max_rss := first
	for sample in r.rss_samples {
		if sample > max_rss {
			max_rss = sample
		}
	}
	// The gate is the second half of the run, not the whole of it: the allocator
	// grows its arena to the churn of the first half and then reuses it, so a
	// process that holds the same connections is bounded exactly when the second
	// half stops growing. A whole-run bound would measure the ramp instead.
	half := r.rss_samples.len / 2
	second_half := max_rss - r.rss_samples[half]
	println('rss over the run: ${first} -> ${max_rss} KB, ${r.rss_samples[half] - first} KB in the first half and ${second_half} KB in the second (${r.rss_samples.len} samples)')
	mut failed := false
	if r.delivered != r.expected {
		println('FAIL delivered: ${r.delivered} of ${r.expected} B reached the peers')
		failed = true
	}
	gated := r.args.seconds >= soak_gate_seconds
	if !gated {
		println('rss gate:   not applied, a ${r.args.seconds} s run has not reached the plateau (${soak_gate_seconds} s or longer does)')
	} else if second_half > soak_rss_growth_kb {
		println('FAIL rss: the second half grew ${second_half} KB, limit ${soak_rss_growth_kb} KB')
		failed = true
	}
	if failed {
		exit(1)
	}
	if gated {
		println('ok: every event was delivered and the resident set stopped growing')
	} else {
		println('ok: every event was delivered')
	}
}

// per_conn is the per-connection cost of a resident-set difference, rounded to
// whole bytes.
fn per_conn(delta_kb i64, connections int) i64 {
	if connections <= 0 {
		return 0
	}
	return delta_kb * 1024 / connections
}

// rate is `count` over `elapsed_ns`, in units per second.
fn rate(count u64, elapsed_ns u64) f64 {
	if elapsed_ns == 0 {
		return 0
	}
	return f64(count) * f64(time.second) / f64(elapsed_ns)
}

// cpu is a thread's CPU time as a percentage of the wall time of the run.
fn cpu(cpu_ns i64, elapsed_ns u64) f64 {
	if elapsed_ns == 0 || cpu_ns < 0 {
		return 0
	}
	return f64(cpu_ns) * 100.0 / f64(elapsed_ns)
}

// ms converts nanoseconds to whole milliseconds.
fn ms(ns u64) u64 {
	return ns / u64(time.millisecond)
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

// wait_until sleeps until the monotonic clock reaches `due`. The deadline is
// absolute, so a slow publish does not shift every later one.
fn wait_until(due u64) {
	for {
		now := time.sys_mono_now()
		if now >= due {
			return
		}
		time.sleep(time.Duration(due - now))
	}
}

// wait_delivered blocks until the peers have read `target` bytes, or until
// `deadline` passes, and reports whether they did. `publish` only queues, so a
// phase is over when the far end has the bytes, not when the call returned.
fn wait_delivered(counters &Counters, target u64, deadline u64) bool {
	for {
		if stdatomic.load_u64(&counters.bytes) >= target {
			return true
		}
		if time.sys_mono_now() >= deadline {
			return false
		}
		time.sleep(10 * time.millisecond)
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

// rlim_infinity is `RLIM_INFINITY`, which is the hard limit on both gate
// platforms, so a hard limit equal to it is no bound.
const rlim_infinity = u64(0xffff_ffff_ffff_ffff)

// rlimit_nofile is `RLIMIT_NOFILE`: 8 on macOS and the BSDs, 7 on Linux. The
// constant is not the same, so the platform picks it.
const rlimit_nofile = $if linux { 7 } $else { 8 }

// ensure_descriptors raises the soft descriptor limit to what the run needs. A
// soak holds two descriptors per connection, a default shell allows 256, and the
// failure that follows is an `EMFILE` from whichever of the dial and the accept
// hits the limit first, which says nothing about the cause.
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
			return error('${connections} connections need ${needed} descriptors and the hard limit is ${limit.rlim_max}; run with --connections below ${(limit.rlim_max - 64) / 2}')
		}
		raised := C.rlimit{
			rlim_cur: needed
			rlim_max: limit.rlim_max
		}
		if C.setrlimit(rlimit_nofile, &raised) != 0 {
			return error('${connections} connections need ${needed} descriptors and the soft limit is ${limit.rlim_cur}; raise it with `ulimit -n ${needed}`')
		}
		println('fds:         raised the soft limit ${limit.rlim_cur} -> ${needed} (hard ${limit.rlim_max})')
	}
}

fn C.clock_gettime(clk_id i32, tp voidptr) i32

// clk_thread_cputime is `CLOCK_THREAD_CPUTIME_ID`, which is 3 on Linux and 16 on
// macOS. The constant is not the same, so the platform picks it.
fn thread_cpu_ns() i64 {
	$if linux {
		return cpu_clock_ns(3)
	} $else $if macos {
		return cpu_clock_ns(16)
	} $else {
		return -1
	}
}

// cpu_clock_ns reads a `struct timespec` the platform fills in, so the benchmark
// needs no declaration of a type the system headers already define.
fn cpu_clock_ns(clk_id i32) i64 {
	mut ts := [2]i64{}
	if C.clock_gettime(clk_id, voidptr(&ts)) != 0 {
		return -1
	}
	return ts[0] * i64(time.second) + ts[1]
}

fn C.proc_pidinfo(pid i32, flavor i32, arg i64, buffer voidptr, buffersize i32) i32

// C.proc_taskinfo is the macOS `struct proc_taskinfo`, which carries the resident
// set size of a process. The benchmark cannot fork a sampler: it holds twenty
// thousand descriptors and a spawn that inherits them fails.
struct C.proc_taskinfo {
	pti_virtual_size      u64
	pti_resident_size     u64
	pti_total_user        u64
	pti_total_system      u64
	pti_threads_user      u64
	pti_threads_system    u64
	pti_policy            i32
	pti_faults            i32
	pti_pageins           i32
	pti_cow_faults        i32
	pti_messages_sent     i32
	pti_messages_received i32
	pti_syscalls_mach     i32
	pti_syscalls_unix     i32
	pti_csw               i32
	pti_threadnum         i32
	pti_numrunning        i32
	pti_priority          i32
}

// proc_pidtaskinfo is the `PROC_PIDTASKINFO` flavor of `proc_pidinfo`.
const proc_pidtaskinfo = 4

// rss_kb returns the resident set size of `pid` in kilobytes, or -1 when the
// platform cannot report it.
fn rss_kb(pid int) i64 {
	$if linux {
		statm := os.read_file('/proc/${pid}/statm') or { return -1 }
		fields := statm.fields()
		if fields.len < 2 {
			return -1
		}
		pages := strconv.parse_int(fields[1], 10, 64) or { return -1 }
		return pages * 4
	} $else $if macos {
		mut info := C.proc_taskinfo{}
		n := C.proc_pidinfo(i32(pid), proc_pidtaskinfo, 0, &info, i32(sizeof(C.proc_taskinfo)))
		if n <= 0 {
			return -1
		}
		return i64(info.pti_resident_size) / 1024
	} $else {
		return -1
	}
}
