module main

import time
import vix

// Benchmark of the `worker_state` slot on the request path. It measures the same
// request twice — once with no key registered and once with one key touched by
// the handler — so the difference is exactly what the lease, the keyed accessor
// and the per-request `reset()` cost. `benchmarks/dispatch.v` measures the
// no-key request on its own.
//
//	v -prod run benchmarks/worker.v

const iters = 200_000
const passes = 5

// State is the app struct the handler reaches through `ctx.app[T]()`.
@[heap]
struct State {
mut:
	hits int
}

// Scratch is the per-request scratch; `reset()` clears the field and keeps the
// object for the next request.
struct Scratch {
mut:
	touched int
}

fn (mut s Scratch) reset() {
	s.touched = 0
}

fn plain_app(state &State) !&vix.App {
	app := vix.new(state)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/users/{id}', fn (mut c vix.Ctx) ! {
			c.app[State]().hits++
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

fn keyed_app(state &State) !&vix.App {
	app := vix.new(state)
	key := app.worker_state(fn () vix.Resettable {
		return &Scratch{}
	})
	app.routes(fn [key] (mut r vix.Router) ! {
		r.get('/users/{id}', fn [key] (mut c vix.Ctx) ! {
			mut scratch := c.worker_state[Scratch](key)
			scratch.touched++
			c.app[State]().hits++
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

fn measure(app &vix.App) i64 {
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
		if best == 0 || ns < best {
			best = ns
		}
	}
	return best
}

fn main() {
	state := &State{}
	plain := plain_app(state)!
	keyed := keyed_app(state)!
	// Interleave the two so a frequency shift does not favour one row.
	mut plain_best := i64(0)
	mut keyed_best := i64(0)
	for _ in 0 .. 2 {
		p := measure(plain)
		k := measure(keyed)
		if plain_best == 0 || p < plain_best {
			plain_best = p
		}
		if keyed_best == 0 || k < keyed_best {
			keyed_best = k
		}
	}
	println('serve_into, no key      ${plain_best:4d} ns/op')
	println('serve_into, one key     ${keyed_best:4d} ns/op')
	println('worker_state cost       ${keyed_best - plain_best:4d} ns/op')
	println('hits                    ${state.hits}')
}
