module main

import time
import vix

// Micro-benchmarks for the middleware chain: one function pointer when the chain is
// composed at registration, one closure per middleware per request when it is not.
//
//	v -prod run benchmarks/middleware.v

const iters = 1_000_000

// handler is the end of every chain. It returns a zero response, so a row
// measures the chain and nothing else.
fn handler(mut c vix.Ctx) ! {
	return vix.Reply{}
}

// gate is one middleware layer with a captured value, like real middleware.
fn gate(enabled bool) vix.Middleware {
	return fn [enabled] (next vix.Handler) vix.Handler {
		return fn [enabled, next] (mut c vix.Ctx) ! {
			if enabled {
				next(mut c)!
			}
			c.resp.text('blocked')
		}
	}
}

// MiddlewareRow is one measured shape of the chain.
struct MiddlewareRow {
	label string
	ns    i64
}

// bench_direct calls the handler with no chain.
fn bench_direct(mut c vix.Ctx) (i64, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		resp := handler(mut c) or { continue }
		sink += resp.status
	}
	return i64(sink), sw.elapsed().nanoseconds() / iters
}

// bench_once calls a chain that was composed before the loop.
fn bench_once(mut c vix.Ctx, chain []vix.Middleware) (i64, i64) {
	h := vix.compose(chain, handler)
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		resp := h(mut c) or { continue }
		sink += resp.status
	}
	return i64(sink), sw.elapsed().nanoseconds() / iters
}

// bench_per_request is the rejected shape: the chain is rebuilt on every call.
fn bench_per_request(mut c vix.Ctx, chain []vix.Middleware) (i64, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		resp := vix.compose(chain, handler)(c) or { continue }
		sink += resp.status
	}
	return i64(sink), sw.elapsed().nanoseconds() / iters
}

fn measure() (i64, []MiddlewareRow) {
	mut c := vix.Ctx{}
	chain := [gate(true), gate(true), gate(true)]
	direct, direct_ns := bench_direct(mut c)
	once, once_ns := bench_once(mut c, chain)
	per_request, per_request_ns := bench_per_request(mut c, chain)
	return direct + once + per_request, [
		MiddlewareRow{
			label: 'no middleware'
			ns:    direct_ns
		},
		MiddlewareRow{
			label: '3 middleware, composed once'
			ns:    once_ns
		},
		MiddlewareRow{
			label: '3 middleware, composed per request'
			ns:    per_request_ns
		},
	]
}

fn main() {
	println('iters = ${iters}')
	// The first pass pays for the CPU frequency ramp, so the whole table is
	// measured twice and the second pass is reported.
	mut rows := []MiddlewareRow{}
	mut checksum := i64(0)
	for _ in 0 .. 2 {
		checksum, rows = measure()
	}
	for row in rows {
		println('${row.label:-32s} ${row.ns:4d} ns/op')
	}
	println('one layer costs ${f64(rows[1].ns - rows[0].ns) / 3.0:.1f} ns')
	if rows[1].ns > 0 {
		println('per-request composition costs ${f64(rows[2].ns) / f64(rows[1].ns):.1f}x')
	}
	println('checksum ${checksum}')
}
