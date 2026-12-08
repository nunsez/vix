module main

import os
import strconv
import strings
import time
import vix
import vix.adapter.fast
import wire

// A fixed-rate soak over a real socket. It sends one request every `1/rps` second
// for `--seconds`, samples `gc_heap_usage()` every thousand requests and records
// every latency, then gates the run: the live heap has to be flat after the
// warmup, the p99 of the second half has to stay within 20% of the first half, and
// `bytes_since_gc` must not grow. The resident set is reported and bounded in both
// builds, because under `-prealloc` the GC heap is not accounted at all.
//
//	v -prod run benchmarks/soak.v -- --seconds 60
//	v -prealloc -prod run benchmarks/soak.v -- --seconds 60
//
// The default rate is a fraction of one loopback connection's capacity, so the
// latency it reports is the request path. A rate far below that measures the
// transport's idle wakeup instead: at 200 req/s the p50 is ~0.5 ms on macOS, while
// the same request costs 73 us when the poller stays hot.
//
// The numbers include the benchmark's own client. Its buffers are allocated before
// the loop and reused, so after the warmup the measurement is the server's.
const default_seconds = 60
const default_rps = 5_000
const max_rps = 100_000

// sample_every is how many requests pass between two heap samples.
const sample_every = 1_000

// rss_every is how many heap samples pass between two resident-set samples. The
// resident set is read through `ps`, which spawns a process, so it is sampled ten
// times less often than the heap: a subprocess every thousand requests would
// itself disturb the rate.
const rss_every = 10

// heap_growth_limit is how much the live heap may move after the warmup. The
// collector grows its heap in steps, so the bound is a plateau check, not equality.
const heap_growth_limit = 4 * 1024 * 1024

// rss_growth_limit is the same bound for the resident set, in kilobytes.
const rss_growth_limit_kb = 8 * 1024

// p99_growth_limit is how much the p99 of the second half may exceed the first,
// plus p99_floor_us: one collection or one descheduling of the benchmark process
// moves a p99 measured in tens of microseconds, and a floor keeps the gate about
// a trend instead of a single pause. The default 60 s run sits far inside it; a
// ten-second run does not.
const p99_growth_limit = 1.2
const p99_floor_us = 100

// Args is the command line of the benchmark.
struct Args {
mut:
	seconds int = default_seconds
	rps     int = default_rps
}

// Sample is one heap measurement, taken every `sample_every` requests. `rss_kb` is
// zero for the samples where the resident set was not read.
struct Sample {
	requests       i64
	heap_size      u64
	bytes_since_gc u64
	rss_kb         i64
}

// Run is everything the report and the gate need.
struct Run {
mut:
	total        i64
	elapsed_ms   i64
	achieved_rps f64
	latencies_us []u32 // one entry per request, in request order
	samples      []Sample
}

// Verdict is one gate line.
struct Verdict {
	label  string
	passed bool
	detail string
}

// State is the application struct. The route does not read it, but an application
// needs one.
@[heap]
struct State {}

// show_item builds the body of the soaked route. It allocates on every request —
// the parameter copy and the builder — so the run has something to reclaim, which
// is what the heap gate watches. It deliberately does not use `vix.json`: `json2`
// initializes a function-static field cache on the first call, and under
// `-prealloc` that call happens inside the request arena, which is then freed.
fn show_item(mut c vix.Ctx) !vix.Response {
	id := c.param_int('id') or { 0 }
	mut sb := strings.new_builder(48)
	sb.write_string('{"id":')
	sb.write_decimal(i64(id))
	sb.write_string(',"name":"vix"}')
	return vix.text(sb.str())
}

fn build() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}', show_item)!
	})!
	return app
}

// parse_args reads `--seconds` and `--rps`. The value after `--` is not a flag, so
// the runner may pass the program's arguments through `v run file.v -- ...`.
fn parse_args() !Args {
	mut args := Args{}
	list := os.args[1..]
	mut i := 0
	for i < list.len {
		flag := list[i]
		if flag == '--' {
			i++
			continue
		}
		if i + 1 >= list.len {
			return error('${flag} needs a value')
		}
		value := strconv.parse_int(list[i + 1], 10, 32) or {
			return error('${flag}: expected an integer, got "${list[i + 1]}"')
		}
		match flag {
			'--seconds' {
				args.seconds = value
			}
			'--rps' {
				args.rps = value
			}
			else {
				return error('unknown flag ${flag}')
			}
		}
		i += 2
	}
	if args.seconds <= 0 {
		return error('--seconds must be positive')
	}
	if args.rps <= 0 || args.rps > max_rps {
		return error('--rps must be between 1 and ${max_rps}')
	}
	return args
}

// soak sends the whole run at the requested rate and records what it saw.
fn soak(mut conn wire.Conn, args Args) !Run {
	interval := u64(time.second / args.rps)
	total := i64(args.seconds) * args.rps
	mut run := Run{
		latencies_us: []u32{cap: int(total)}
		samples:      []Sample{cap: int(total / sample_every) + 1}
	}
	start := time.sys_mono_now()
	mut next := start
	for i := i64(0); i < total; i++ {
		now := time.sys_mono_now()
		if next > now {
			behind := next - now
			// Sleep for the bulk of the gap and spin for the last 100 µs: a sleep
			// overshoots by more than that, and the rate has to hold at the start of
			// each interval, not on average.
			if behind > 100_000 {
				time.sleep(time.Duration(behind - 100_000))
			}
			for time.sys_mono_now() < next {
			}
		}
		request_start := time.sys_mono_now()
		reply := conn.do('GET', '/users/42')!
		if reply.status != 200 {
			return error('request ${i}: expected 200, got ${reply.status}')
		}
		run.latencies_us << u32((time.sys_mono_now() - request_start) / 1000)
		if i % i64(sample_every) == 0 {
			usage := gc_heap_usage()
			run.samples << Sample{
				requests:       i
				heap_size:      u64(usage.heap_size)
				bytes_since_gc: u64(usage.bytes_since_gc)
				rss_kb:         if i % i64(sample_every * rss_every) == 0 { rss_kb() } else { 0 }
			}
		}
		next += interval
	}
	elapsed := time.sys_mono_now() - start
	run.total = total
	run.elapsed_ms = i64(elapsed / 1_000_000)
	run.achieved_rps = f64(total) / (f64(elapsed) / 1_000_000_000.0)
	return run
}

// percentile returns the p-th percentile of a sorted slice, p in 0.0..1.0.
fn percentile(sorted []u32, p f64) u32 {
	if sorted.len == 0 {
		return 0
	}
	return sorted[int(f64(sorted.len - 1) * p)]
}

// rss_kb returns the resident set size of this process in kilobytes, or -1 when
// the platform cannot report it.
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

fn megabytes(bytes u64) f64 {
	return f64(bytes) / (1024.0 * 1024.0)
}

// report prints the run and returns the gate lines.
fn report(run Run, args Args) ![]Verdict {
	warmup := int(run.total / 10)
	if warmup >= run.latencies_us.len {
		return error('the run is too short to warm up')
	}
	measured := run.latencies_us[warmup..]
	half := measured.len / 2
	mut first_half := measured[..half].clone()
	mut second_half := measured[half..].clone()
	first_half.sort()
	second_half.sort()
	mut sorted := measured.clone()
	sorted.sort()
	p50 := percentile(sorted, 0.50)
	p99 := percentile(sorted, 0.99)
	max := sorted[sorted.len - 1]
	first_p99 := percentile(first_half, 0.99)
	second_p99 := percentile(second_half, 0.99)
	println('requests ${run.total} at ${args.rps} req/s, ${f64(run.elapsed_ms) / 1000.0:.1f} s, achieved ${run.achieved_rps:.0f} req/s')
	println('latency us: p50 ${p50}, p99 ${p99}, max ${max}; warmup ${warmup} requests')
	println('p99 us: first half ${first_p99}, second half ${second_p99}')

	mut verdicts := []Verdict{cap: 4}
	allowed_p99 := u32(f64(first_p99) * p99_growth_limit) + p99_floor_us
	verdicts << Verdict{
		label:  'p99 stable'
		passed: second_p99 <= allowed_p99
		detail: 'second half ${second_p99} us against ${first_p99} us, limit ${allowed_p99} us'
	}
	// The heap lines are only meaningful when the collector accounts for the
	// allocations: `-prealloc` and `-gc none` report zero bytes (E85).
	usage := gc_heap_usage()
	mut accounted := false
	$if prealloc {
		accounted = false
	} $else {
		accounted = u64(usage.heap_size) > 0
	}
	after_warmup := run.samples.filter(it.requests >= i64(warmup))
	if after_warmup.len < 2 {
		println('heap and rss: the run is too short to sample after the warmup, skipped')
		return verdicts
	}
	if accounted {
		mut min_heap := after_warmup[0].heap_size
		mut max_heap := after_warmup[0].heap_size
		for sample in after_warmup {
			if sample.heap_size < min_heap {
				min_heap = sample.heap_size
			}
			if sample.heap_size > max_heap {
				max_heap = sample.heap_size
			}
		}
		growth := max_heap - min_heap
		println('heap MB: min ${megabytes(min_heap):.2f}, max ${megabytes(max_heap):.2f} after warmup')
		verdicts << Verdict{
			label:  'heap flat'
			passed: growth <= heap_growth_limit
			detail: 'moved ${megabytes(growth):.2f} MB after the warmup, limit ${megabytes(u64(heap_growth_limit)):.0f} MB'
		}
		mut first_since := u64(0)
		mut second_since := u64(0)
		for i, sample in after_warmup {
			if i < after_warmup.len / 2 {
				if sample.bytes_since_gc > first_since {
					first_since = sample.bytes_since_gc
				}
			} else if sample.bytes_since_gc > second_since {
				second_since = sample.bytes_since_gc
			}
		}
		println('bytes_since_gc MB: first half max ${megabytes(first_since):.2f}, second half max ${megabytes(second_since):.2f}')
		verdicts << Verdict{
			label:  'bytes_since_gc not growing'
			passed: second_since <= first_since * 2 + 64 * 1024
			detail: 'second half max ${megabytes(second_since):.2f} MB against ${megabytes(first_since):.2f} MB'
		}
	} else {
		println('heap MB: not accounted in this build, skipped')
	}

	rss_samples := after_warmup.filter(it.rss_kb > 0)
	if rss_samples.len >= 2 {
		first_rss := rss_samples[0].rss_kb
		mut max_rss := first_rss
		for sample in rss_samples {
			if sample.rss_kb > max_rss {
				max_rss = sample.rss_kb
			}
		}
		growth := max_rss - first_rss
		println('rss MB: ${f64(first_rss) / 1024.0:.1f} at the warmup, max ${f64(max_rss) / 1024.0:.1f} over ${rss_samples.len} samples')
		// Under `-prealloc` the BSD backend of the transport hands the append
		// handler a fresh output buffer per request and does not reclaim it (E115),
		// so the resident set grows for a reason that is not vix's request path.
		$if prealloc {
			$if macos || freebsd || openbsd || netbsd {
				println('rss growth: not gated under -prealloc on BSD, the transport does not reclaim its buffer')
				return verdicts
			}
		}
		verdicts << Verdict{
			label:  'rss bounded'
			passed: growth <= rss_growth_limit_kb
			detail: 'grew ${growth} KB after the warmup, limit ${rss_growth_limit_kb} KB'
		}
	}
	return verdicts
}

fn main() {
	execute() or { panic(err) }
}

fn execute() ! {
	args := parse_args()!
	app := build()!
	addr := wire.free_addr()!
	app.listen(addr)
	mut done := chan string{}
	spawn run_server(app, done)
	wire.wait_listening(addr, 5 * time.second)!
	mut conn := wire.dial(addr, 5 * time.second)!
	run := soak(mut conn, args)!
	conn.close()!
	app.stop()!
	message := <-done
	if message != '' {
		return error('the server stopped with an error: ${message}')
	}
	verdicts := report(run, args)!
	mut failed := false
	for verdict in verdicts {
		if verdict.passed {
			println('PASS ${verdict.label}: ${verdict.detail}')
		} else {
			println('FAIL ${verdict.label}: ${verdict.detail}')
			failed = true
		}
	}
	if failed {
		return error('the soak gate failed')
	}
}

fn run_server(app &vix.App, done chan string) {
	mut message := ''
	app.run(fast.new()) or { message = err.msg() }
	done <- message
}
