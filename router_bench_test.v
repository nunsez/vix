module vix

import os
import time

// Micro-benchmark for route matching: a fixed 4-segment path against a growing
// route table, a hit and a miss for each size. It measures `Trie.match` only —
// no handler, no Ctx — and is gated behind VIX_BENCH so that `v test .` stays
// fast:
//
//	env VIX_BENCH=1 v -prod test router_bench_test.v
const bench_iters = 300_000

// bench_route_count is the table size of each row.
const bench_route_counts = [10, 100, 1_000, 10_000]

fn bench_handler(mut _ Ctx) !Response {
	return text('ok')
}

// bench_router registers `routes` distinct static patterns.
fn bench_router(routes int) Router {
	mut r := new_router()
	for i in 0 .. routes {
		r.get('/r${i}/a/b/c', bench_handler) or { panic(err) }
	}
	return r
}

// bench_match returns the checksum and the ns/op of `iters` matches of `path`.
// The bytes are prepared once, outside the loop, so the measurement is the
// match and not the conversion.
fn bench_match(r &Router, path []u8, iters int) (i64, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		res := r.trie.match(.get, path)
		sink += res.handler
	}
	return i64(sink), sw.elapsed().nanoseconds() / iters
}

fn bench_one(routes int, iters int) {
	r := bench_router(routes)
	hit, hit_ns := bench_match(r, '/r${routes / 2}/a/b/c'.bytes(), iters)
	miss, miss_ns := bench_match(r, '/missing/a/b/c'.bytes(), iters)
	println('${routes:6d} routes, ${r.trie.nodes.len:7d} nodes: hit ${hit_ns:4d} ns/op, miss ${miss_ns:4d} ns/op (checksum ${hit + miss})')
}

fn test_router_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	// The first measured loop pays for map warmup and the CPU frequency ramp, so
	// it is run and thrown away before the rows that are reported.
	warm := bench_router(10)
	bench_match(warm, '/r5/a/b/c'.bytes(), bench_iters)
	for routes in bench_route_counts {
		bench_one(routes, bench_iters)
	}
}
