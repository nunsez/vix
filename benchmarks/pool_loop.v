module main

// This benchmark measures what the worker pool exists for: a message handler that
// blocks for 50 ms must not hold the event loop. The same load runs in three modes —
// a handler that does nothing, one that sleeps on the loop, and one that submits the
// sleep to `pool` — and each mode reports the p99 of the loop's own turn.
//
// The probe is a second connection with `tick: 1ms`: its callback runs on the loop
// thread, so the interval between two ticks is how long the loop was busy with
// something else. A tick that arrives 50 ms late is a loop that spent 50 ms in a
// handler, which is the number a blocking job would cost every other connection.
//
//	v -prod run benchmarks/pool_loop.v
//
// The three modes run one after another, each for `measure_window`, and the gates at
// the end are the claim: the inline mode has to show the block, and the pool mode has
// to stay within the slack of the idle one.

import net
import sync.stdatomic
import time
import vix.hub
import vix.pool

// tick_interval is how often the probe asks the loop to run it. One millisecond is
// below every number this benchmark reports, so the resolution of a measurement is the
// clock's millisecond and not the timer's.
const tick_interval = 1 * time.millisecond

// job_duration is the blocking call the pool is supposed to absorb. Fifty milliseconds
// is a slow query or a mail relay: long enough that a handler waiting on it is visible
// in the loop's turn, short enough to run forty of them in two seconds.
const job_duration = 50 * time.millisecond

// publish_interval is the gap between two messages. Ten milliseconds against a 50 ms
// job means the load is real: a loop that runs the job itself falls behind at once.
const publish_interval = 10 * time.millisecond

// message_count is how many messages one mode publishes. Forty is enough to saturate
// the inline mode for the whole window and to keep the pool busy without filling its
// queue.
const message_count = 40

// measure_window is how long the loop runs after the first message. Every mode
// measures the same window, so the p99 of one mode is comparable with the p99 of
// another: the sample count is the window divided by the tick, not the number of
// messages.
const measure_window = 2000 * time.millisecond

// payload_len is the size of one message. The benchmark measures the loop's turn and
// not a parser, so the message is a fixed-size token that the handler can count.
const payload_len = 8

// settle is how long the benchmark lets the pool finish the jobs it still holds after
// the loop stops.
const settle = 5 * time.second

// pool_workers is the size of the pool. Eight workers drain forty 50 ms jobs in about
// 250 ms, so the queue never fills and the measurement is of the loop and not of the
// backpressure.
const pool_workers = 8

// p99_slack is how far the pool mode may sit above the idle mode. The loop still has
// work to do — a submit, a read, a tick — so the two are not equal; a millisecond of
// scheduling noise and a few submits are what the slack covers.
const p99_slack = 5 * time.millisecond

// Mode is what the message handler does with the blocking call.
enum Mode {
	// idle does nothing, so it is the floor the loop can reach.
	idle
	// inline sleeps on the loop thread, which is the failure the pool prevents.
	inline
	// pooled hands the sleep to the worker pool and returns at once.
	pooled
}

// WorkConn is the hub's end of one socket. `TcpConn.handle` is not the descriptor:
// `dial_tcp` fills `sock` and leaves `handle` zero, and only `accept` sets it.
struct WorkConn {
	conn &net.TcpConn
}

fn (c &WorkConn) fd() int {
	return c.conn.sock.handle
}

fn (mut c WorkConn) close() ! {
	c.conn.close()!
}

// Probe is the tick recorder. It is touched only by the loop thread — the callback is
// the loop's — and read by the main thread after the loop has returned.
struct Probe {
mut:
	last   i64
	deltas []i64
}

// Work is the message handler's state: the mode, the pool and the count of messages it
// saw. The count is atomic because the main thread reads it after the loop stops.
struct Work {
	mode Mode
	pool &pool.Pool = unsafe { nil }
	seen u64
}

// probe_tick records the gap since the previous tick. A gap that is much larger than
// `tick_interval` is a turn the loop spent elsewhere.
fn probe_tick(mut c hub.Client) {
	unsafe {
		probe := &Probe(c.data)
		now := time.sys_mono_now()
		if probe.last != 0 {
			probe.deltas << now - probe.last
		}
		probe.last = now
	}
}

// on_message runs the blocking call once per message the read carried, in the way the
// mode asks for.
fn on_message(mut c hub.Client, data []u8) {
	work := unsafe { &Work(c.data) }
	count := u64(data.len / payload_len)
	for _ in 0 .. count {
		match work.mode {
			.idle {}
			.inline {
				time.sleep(job_duration)
			}
			.pooled {
				work.pool.submit(fn () ! {
					time.sleep(job_duration)
				}) or {}
			}
		}
	}
	stdatomic.add_u64(&work.seen, int(count))
}

// Report is what one mode measured.
struct Report {
	mode   Mode
	ticks  int
	p50_ns i64
	p99_ns i64
	max_ns i64
	seen   u64
}

// run_mode starts a hub, a probe and a publisher, and returns what the probe saw.
fn run_mode(mode Mode) !Report {
	mut workers := pool.new(workers: pool_workers)!
	mut h := hub.new()!
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut peers := []&net.TcpConn{cap: 2}
	mut servers := []&net.TcpConn{cap: 2}
	for _ in 0 .. 2 {
		mut peer := net.dial_tcp(addr.str())!
		mut server := listener.accept()!
		peers << peer
		servers << server
	}
	listener.close()!
	work := &Work{
		mode: mode
		pool: workers
	}
	mut work_client := h.attach(&WorkConn{
		conn: servers[0]
	}, hub.Handler{
		on_data: on_message
	})!
	work_client.data = voidptr(work)
	probe := &Probe{}
	mut probe_client := h.attach(&WorkConn{
		conn: servers[1]
	}, hub.Handler{
		tick:    tick_interval
		on_tick: probe_tick
	})!
	probe_client.data = voidptr(probe)

	// The loop owns its thread from here: `run` returns when `stop` reaches it, and the
	// main thread publishes and then waits for that return.
	done := chan bool{cap: 1}
	spawn fn [mut h, done] () {
		h.run() or {}
		done <- true
	}()
	// The probe's first tick is armed by `attach`, so the loop is running before the
	// first message is written.
	time.sleep(2 * tick_interval)

	mut publisher := peers[0]
	payload := []u8{len: payload_len, init: `x`}
	start := time.sys_mono_now()
	for _ in 0 .. message_count {
		publisher.write(payload) or {}
		time.sleep(publish_interval)
	}
	// Every mode measures the same window, so the modes are compared on the same number
	// of turns and not on how fast their work finished.
	// `sys_mono_now` counts nanoseconds, so the remaining window is already a
	// `time.Duration` and is not multiplied by `time.millisecond` a second time.
	left := i64(measure_window) - i64(time.sys_mono_now() - start)
	if left > 0 {
		time.sleep(time.Duration(left))
	}
	h.stop()
	_ := <-done
	workers.close_until(time.sys_mono_now() + u64(settle))
	peers[0].close() or {}
	peers[1].close() or {}
	mut deltas := probe.deltas.clone()
	deltas.sort()
	return Report{
		mode:   mode
		ticks:  deltas.len
		p50_ns: quantile(deltas, 0.50)
		p99_ns: quantile(deltas, 0.99)
		max_ns: quantile(deltas, 1.0)
		seen:   work.seen
	}
}

// quantile returns the `p` quantile of `values`, which must be sorted, in
// milliseconds. An empty slice is zero rather than a panic: a mode that recorded no
// tick is reported as a zero row and fails its gate.
fn quantile(values []i64, p f64) i64 {
	if values.len == 0 {
		return 0
	}
	mut index := int(f64(values.len - 1) * p)
	if index < 0 {
		index = 0
	}
	if index >= values.len {
		index = values.len - 1
	}
	return values[index]
}

// print_report writes one row of the table.
fn print_report(r Report) {
	println('${r.mode.str():-7} ticks ${r.ticks:5}  messages ${r.seen:3}  p50 ${r.p50_ns / 1000:6} us  p99 ${r.p99_ns / 1000:6} us  max ${r.max_ns / 1000:6} us')
}

fn main() {
	println('loop turn: ${tick_interval / time.millisecond} ms tick, ${job_duration / time.millisecond} ms job, ${message_count} messages every ${publish_interval / time.millisecond} ms, ${measure_window / time.millisecond} ms window')
	mut reports := []Report{cap: 3}
	for mode in [Mode.idle, Mode.inline, Mode.pooled] {
		report := run_mode(mode) or {
			eprintln('pool_loop: ${err}')
			exit(1)
		}
		print_report(report)
		reports << report
	}
	idle := reports[0]
	inline := reports[1]
	pooled := reports[2]
	// The block has to be visible, or the run measured nothing: an inline handler that
	// does not move the loop's p99 means the messages never reached it.
	if inline.p99_ns < job_duration * 8 / 10 {
		eprintln('pool_loop: the inline mode did not block the loop (p99 ${inline.p99_ns / 1000} us for a ${job_duration / time.millisecond} ms job)')
		exit(1)
	}
	// The claim: a blocking job submitted to the pool costs the loop no more than the
	// slack above an idle loop, and an order of magnitude less than running it inline.
	if pooled.p99_ns > idle.p99_ns + p99_slack {
		eprintln('pool_loop: the pool moved the loop p99 to ${pooled.p99_ns / 1000} us from ${idle.p99_ns / 1000} us')
		exit(1)
	}
	if pooled.p99_ns * 5 > inline.p99_ns {
		eprintln('pool_loop: the pool p99 ${pooled.p99_ns / 1000} us is not far below the inline ${inline.p99_ns / 1000} us')
		exit(1)
	}
	println('pool keeps the loop at ${pooled.p99_ns / 1000} us p99 against ${inline.p99_ns / 1000} us inline and ${idle.p99_ns / 1000} us idle')
}
