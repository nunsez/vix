module main

import time
import vix

// Benchmark of one request through the in-process dispatch entry point: the
// limits, the match, the path values, the handler and the response. It is the
// cost a transport adapter pays per request on top of its own I/O, and the row a
// change to `App.serve_into` has to be measured against.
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
		r.get('/users/{id}', fn (mut c vix.Ctx) !vix.Response {
			c.app[State]().hit()
			return vix.text(c.param('id'))
		})!
	})!
	return app
}

fn main() {
	state := &State{}
	app := dispatch_app(state)!
	raw := &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/users/42'.bytes()
	}
	mut ctx := vix.Ctx{}
	// The first pass pays for the CPU frequency ramp, so it is not reported.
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
	println('hits                      ${state.hits}')
}
