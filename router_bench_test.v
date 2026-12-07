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

// bench_match_convert is the rejected shape: the path is turned into bytes on
// every iteration, which copies the string.
fn bench_match_convert(r &Router, path string, iters int) (i64, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		res := r.trie.match(.get, path.bytes())
		sink += res.handler
	}
	return i64(sink), sw.elapsed().nanoseconds() / iters
}

// BenchRow is one measured table size.
struct BenchRow {
	routes   int
	nodes    int
	hit      i64
	miss     i64
	convert  i64
	checksum i64
}

fn bench_measure(routes int, iters int) BenchRow {
	r := bench_router(routes)
	hit, hit_ns := bench_match(r, '/r${routes / 2}/a/b/c'.bytes(), iters)
	miss, miss_ns := bench_match(r, '/missing/a/b/c'.bytes(), iters)
	convert, convert_ns := bench_match_convert(r, '/r${routes / 2}/a/b/c', iters)
	return BenchRow{
		routes:   routes
		nodes:    r.trie.nodes.len
		hit:      hit_ns
		miss:     miss_ns
		convert:  convert_ns
		checksum: hit + miss + convert
	}
}

fn test_router_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	// The first pass over each size pays for map warmup and the CPU frequency
	// ramp, so the whole table is measured twice and the second pass is printed.
	mut rows := []BenchRow{}
	for _ in 0 .. 2 {
		rows = []BenchRow{cap: bench_route_counts.len}
		for routes in bench_route_counts {
			rows << bench_measure(routes, bench_iters)
		}
	}
	for row in rows {
		println('${row.routes:6d} routes, ${row.nodes:7d} nodes: hit ${row.hit:4d} ns/op, miss ${row.miss:4d} ns/op, bytes() per iteration ${row.convert:4d} ns/op (checksum ${row.checksum})')
	}
}
