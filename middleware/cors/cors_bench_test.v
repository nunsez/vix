module cors

import os
import time
import vix

// Micro-benchmark for the middleware: what a grant and a preflight add to the
// request path, and what the header accessor costs. It is gated behind VIX_BENCH so
// that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test middleware/cors/cors_bench_test.v
const cors_bench_iters = 300_000

// bench_origin is the raw header block a browser sends for a cross-origin call,
// and bench_preflight is the block of a preflight. The names come from
// `HeaderName`, so the fixture cannot drift from the middleware.
fn bench_origin() string {
	return '${vix.HeaderName.origin.str()}: https://app.example\r\n'
}

fn bench_preflight_headers() string {
	return '${vix.HeaderName.origin.str()}: https://app.example\r\n' +
		'${vix.HeaderName.access_control_request_method.str()}: POST\r\n' +
		'${vix.HeaderName.access_control_request_headers.str()}: Content-Type\r\n'
}

// BenchState is the application struct the rows serve from.
struct BenchState {}

// bench_app builds the same route with and without the middleware, so a row differs
// in nothing else.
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

// bench_request serves one `RawRequest` through the public dispatcher, the way an
// adapter does, so the row measures the framework and not the test client.
fn bench_request(label string, mw vix.Middleware, method string, headers string) ! {
	app := bench_app(mw)!
	raw := &vix.RawRequest{
		method:  method.bytes()
		path:    '/users/42'.bytes()
		headers: headers.bytes()
	}
	mut c := vix.Ctx{}
	app.serve_into(mut c, raw)
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	mut sink := 0
	for _ in 0 .. cors_bench_iters {
		app.serve_into(mut c, raw)
		sink += c.resp.status
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / cors_bench_iters
	bytes := f64(after - before) / cors_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
}

// bench_all runs every row once. The test runs it twice and the second pass is the
// one to read: the first pays for the CPU frequency ramp.
fn bench_all() ! {
	bench_request('request, no middleware', vix.Middleware(unsafe { nil }), 'GET', '')!
	bench_request('request, wildcard grant', new(CorsOpts{}), 'GET', bench_origin())!
	bench_request('request, echoed origin', new(CorsOpts{ origins: ['https://app.example'] }), 'GET', bench_origin())!
	bench_request('preflight, no middleware', vix.Middleware(unsafe { nil }), 'OPTIONS', bench_preflight_headers())!
	bench_request('preflight', new(CorsOpts{}), 'OPTIONS', bench_preflight_headers())!
}

fn test_cors_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	bench_all() or { panic(err.msg()) }
	bench_all() or { panic(err.msg()) }
}
