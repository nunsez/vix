module main

import time

const clock_iters = 100_000
const clock_threads = 4

// clock_worker reads one clock repeatedly so the elapsed time is the clock's
// cost and not the loop's bookkeeping.
fn clock_worker(which int, iters int, done chan bool) {
	mut acc := i64(0)
	for _ in 0 .. iters {
		acc += match which {
			0 { time.now().unix_milli() }
			1 { time.utc().unix_milli() }
			else { time.ticks() }
		}
	}
	if acc == 0 {
		println('')
	}
	done <- true
}

fn clock_run(which int, threads int) i64 {
	start := time.sys_mono_now()
	mut done := chan bool{cap: threads}
	for _ in 0 .. threads {
		spawn clock_worker(which, clock_iters, done)
	}
	for _ in 0 .. threads {
		_ = <-done
	}
	elapsed := time.sys_mono_now() - start
	return i64(elapsed) / i64(threads * clock_iters)
}

fn clock_measure(which int, threads int) i64 {
	_ = clock_run(which, threads)
	return clock_run(which, threads)
}

fn main() {
	names := ['time.now().unix_milli()', 'time.utc().unix_milli()', 'time.ticks()']
	for pass in 0 .. 2 {
		println('pass ${pass + 1}:')
		for which, name in names {
			one := clock_measure(which, 1)
			many := clock_measure(which, clock_threads)
			println('  ${name}: 1 thread ${one} ns/op, ${clock_threads} threads ${many} ns/op')
		}
	}
}
