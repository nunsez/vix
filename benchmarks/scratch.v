module main

import time
import vix

// Benchmark of the `scratch` store on the request path. It measures the same
// request three times — with no key registered, with a key registered but not
// touched, and with one key touched by the handler — so the rows separate the
// per-request store enter/leave from the keyed accessor and the per-request
// `reset()`. `benchmarks/dispatch.v` measures the no-key request on its own.
//
//	v -prod run benchmarks/scratch.v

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

fn registered_app(state &State) !&vix.App {
	app := vix.new(state)
	_ := app.scratch[Scratch]()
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
	key := app.scratch[Scratch]()
	app.routes(fn [key] (mut r vix.Router) ! {
		r.get('/users/{id}', fn [key] (mut c vix.Ctx) ! {
			mut scratch := c.scratch[Scratch](key)
			scratch.touched++
			c.app[State]().hits++
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

fn measure(app &vix.App) i64 {
	store := &vix.ScratchStore{}
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		path:    '/users/42'.bytes()
		scratch: store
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
	registered := registered_app(state)!
	keyed := keyed_app(state)!
	// Interleave the rows so a frequency shift does not favour one of them.
	mut plain_best := i64(0)
	mut registered_best := i64(0)
	mut keyed_best := i64(0)
	for _ in 0 .. 2 {
		p := measure(plain)
		r := measure(registered)
		k := measure(keyed)
		if plain_best == 0 || p < plain_best {
			plain_best = p
		}
		if registered_best == 0 || r < registered_best {
			registered_best = r
		}
		if keyed_best == 0 || k < keyed_best {
			keyed_best = k
		}
	}
	println('serve_into, no key      ${plain_best:4d} ns/op')
	println('serve_into, registered  ${registered_best:4d} ns/op')
	println('serve_into, one key     ${keyed_best:4d} ns/op')
	println('registered cost    ${registered_best - plain_best:4d} ns/op')
	println('scratch cost       ${keyed_best - plain_best:4d} ns/op')
	println('hits                    ${state.hits}')
}
