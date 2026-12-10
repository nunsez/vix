module main

import time
import vix

// Benchmark of one request through the in-process dispatch entry point: the
// limits, the match, the path values, the handler and the response. It is the
// cost a transport adapter pays per request on top of its own I/O, and the row a
// change to `App.serve_into` has to be measured against.
//
// The second app reads nothing — no header, no path value, no body — so its
// allocated bytes are the dispatcher's own floor. The param row is measured next
// to it because the decoded value is the handler's allocation, not the core's.
//
//	v -prod run benchmarks/dispatch.v

const iters = 200_000
const passes = 5

// State is the app struct the handler reaches through `ctx.app[T]()`, so the
// measurement covers the state lookup as well.
@[heap]
struct State {
mut:
	hits int
}

fn (mut s State) hit() {
	s.hits++
}

// dispatch_app builds an app with one route that takes a path value and echoes
// it, which is the smallest request that exercises every step of the dispatcher.
fn dispatch_app(state &State) !&vix.App {
	app := vix.new(state)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}', fn (mut c vix.Ctx) ! {
			c.app[State]().hit()
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

// plain_app builds an app whose route reads nothing, so the row it serves is the
// allocation floor of the dispatcher and nothing else.
fn plain_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ping', fn (mut c vix.Ctx) ! {
			c.resp.text('pong')
		})!
	})!
	return app
}

// bench_ns serves `raw` for `passes` timed runs and prints the best. The first
// pass pays for the CPU frequency ramp, so it is not reported.
fn bench_ns(app &vix.App, raw &vix.RawRequest, mut ctx vix.Ctx) {
	for _ in 0 .. 20_000 {
		app.serve_into(mut ctx, raw)
	}
	mut best := i64(0)
	for _ in 0 .. passes {
		sw := time.new_stopwatch()
		for _ in 0 .. iters {
			app.serve_into(mut ctx, raw)
		}
		ns := sw.elapsed().nanoseconds() / iters
		println('serve_into(mut ctx, raw)  ${ns:4d} ns/op')
		if best == 0 || ns < best {
			best = ns
		}
	}
	println('best                      ${best:4d} ns/op')
}

// bench_bytes prints the bytes one request allocates. `gc_heap_usage().total_bytes`
// is cumulative, so its delta over the loop is the allocation. A build that does
// not account the heap (`-gc none`, `-prealloc`) reports zero and the row is
// skipped instead of passed by construction (E85).
fn bench_bytes(label string, app &vix.App, raw &vix.RawRequest, mut ctx vix.Ctx) {
	if gc_heap_usage().total_bytes == 0 {
		println('${label:-25s} skipped: the heap is not accounted in this build')
		return
	}
	for _ in 0 .. 20_000 {
		app.serve_into(mut ctx, raw)
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. iters {
		app.serve_into(mut ctx, raw)
	}
	after := gc_heap_usage().total_bytes
	println('${label:-25s} ${f64(after - before) / iters:4.0f} B/op')
}

fn main() {
	state := &State{}
	app := dispatch_app(state)!
	raw := &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/users/42'.bytes()
	}
	mut ctx := vix.Ctx{}
	bench_ns(app, raw, mut ctx)
	println('hits                      ${state.hits}')

	plain := plain_app()!
	plain_raw := &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/ping'.bytes()
	}
	mut plain_ctx := vix.Ctx{}
	bench_bytes('GET /ping (no reads)', plain, plain_raw, mut plain_ctx)
	bench_bytes('GET /users/{id} (param)', app, raw, mut ctx)
}
