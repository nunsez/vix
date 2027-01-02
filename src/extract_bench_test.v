module vix

import os
import time

// Micro-benchmark for `extract_params`: the price of the path values once the
// route is known to have matched, measured on a pattern with one param and a
// wildcard tail and on a two-param pattern. It is a separate binary from
// `router_bench_test.v` on purpose — adding code to a benchmark program shifts
// the rows it already had by about 10 ns, which would make the matcher numbers
// incomparable with the recorded ones.
//
//	env VIX_BENCH=1 v -prod -stats test extract_bench_test.v
const extract_iters = 300_000

// bench_extract returns the ns/op of `iters` extractions into a reused slice,
// which is what a `Ctx` does through `reset()`.
fn bench_extract(segments []Segment, path []u8, iters int) i64 {
	mut sink := 0
	mut params := []ParamKV{cap: 4}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		params.clear()
		extract_params(segments, path, mut params)
		sink += params.len
	}
	return sw.elapsed().nanoseconds() / iters
}

fn test_extract_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	one := parse_pattern('/p500/{id}/a/{*rest}')!
	two := parse_pattern('/users/{id}/posts/{post}')!
	// Measured twice and the second pass reported: the first pays for the CPU
	// frequency ramp.
	mut one_ns := i64(0)
	mut two_ns := i64(0)
	for _ in 0 .. 2 {
		one_ns = bench_extract(one, '/p500/42/a/b/c'.bytes(), extract_iters)
		two_ns = bench_extract(two, '/users/42/posts/7'.bytes(), extract_iters)
	}
	println('extract: 1 param + wildcard ${one_ns:4d} ns/op, 2 params ${two_ns:4d} ns/op')
}
