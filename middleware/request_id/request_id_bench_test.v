module request_id

import os
import time
import vix
import vix.test
import vix.uuidv7

// Micro-benchmark for the middleware and the generator it uses. It is gated
// behind VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test middleware/request_id/request_id_bench_test.v
const id_bench_iters = 300_000

// BenchState is the application struct the rows serve from.
struct BenchState {}

// bench_app builds the same route with and without the middleware, so a row
// differs in nothing else.
fn bench_app(mw vix.Middleware) !&vix.App {
	app := vix.new(&BenchState{})
	if !isnil(mw) {
		app.use(mw)
	}
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

// bench_request measures one request through the in-process client.
fn bench_request(label string, mw vix.Middleware, inbound string) ! {
	app := bench_app(mw)!
	mut client := test.new(app)
	if inbound != '' {
		client.header_custom('X-Request-Id', inbound)
	}
	client.get('/users/42')
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	mut sink := 0
	if inbound != '' {
		for _ in 0 .. id_bench_iters {
			sink += client.header_custom('X-Request-Id', inbound).get('/users/42').text().len
		}
	} else {
		for _ in 0 .. id_bench_iters {
			sink += client.get('/users/42').text().len
		}
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	println('${label}: ${f64(elapsed) / id_bench_iters:.1f} ns/op, ${f64(after - before) / id_bench_iters:.0f} B/op (sink ${sink})')
}

// bench_generator measures the id alone: the clock, the atomic counter and the
// 36-byte text.
fn bench_generator() ! {
	g := uuidv7.new()!
	mut sink := 0
	for _ in 0 .. id_bench_iters {
		sink += g.next().len
	}
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	for _ in 0 .. id_bench_iters {
		sink += g.next().len
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	println('uuidv7.next: ${f64(elapsed) / id_bench_iters:.1f} ns/op, ${f64(after - before) / id_bench_iters:.0f} B/op (sink ${sink})')
}

// bench_all runs every row once. The test runs it twice and the second pass is
// the one to read: the first pays for the CPU frequency ramp.
fn bench_all() ! {
	bench_request('request, no middleware', vix.Middleware(unsafe { nil }), '')!
	bench_request('request, generated id', new(RequestIdOpts{}), '')!
	bench_request('request, inbound id', new(RequestIdOpts{}), '01J8Z9K3V7Q2M4N6P8R0S2T4V6')!
	bench_generator()!
}

fn test_request_id_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	bench_all() or { panic(err.msg()) }
	bench_all() or { panic(err.msg()) }
}
