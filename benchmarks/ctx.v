module main

import time
import vix

// Micro-benchmarks for the request-scoped types: the cost of a fresh Ctx, of
// resetting a reused one and of the accessors that need no adapter data. The
// borrowed accessors (path, header, body) need a RawRequest filled by an
// adapter and are measured with the adapter, not here.
//
//	v -prod run benchmarks/ctx.v

const iters = 1_000_000

// Sink keeps the loop results alive so the compiler cannot drop a loop.
struct Sink {
mut:
	total i64
}

fn (mut s Sink) add(v i64) {
	s.total += v
}

// report prints one measurement and returns its ns/op.
fn report(label string, ns i64) i64 {
	println('${label:-32s} ${ns:4d} ns/op')
	return ns
}

fn bench_alloc() i64 {
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c := &vix.Ctx{}
		s.add(i64(c.params.len) + 1)
	}
	return report('&Ctx{}', sw.elapsed().nanoseconds() / iters)
}

fn bench_reset_empty() i64 {
	mut c := &vix.Ctx{}
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.reset()
		s.add(i64(c.params.len) + 1)
	}
	return report('reset() (empty)', sw.elapsed().nanoseconds() / iters)
}

fn bench_reset_filled() i64 {
	mut c := &vix.Ctx{}
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.params << vix.ParamKV{
			key:   'id'
			value: '42'
		}
		c.params << vix.ParamKV{
			key:   'slug'
			value: 'hello'
		}
		c.state << vix.StateKV{
			key:   'user'
			typ:   'main.User'
			value: unsafe { nil }
		}
		c.reset()
		s.add(i64(c.params.len) + 1)
	}
	return report('fill 2 params + 1 state + reset', sw.elapsed().nanoseconds() / iters)
}

fn bench_param() i64 {
	mut c := &vix.Ctx{
		params: [
			vix.ParamKV{
				key:   'id'
				value: '42'
			},
			vix.ParamKV{
				key:   'slug'
				value: 'hello%20world'
			},
			vix.ParamKV{
				key:   'rest'
				value: 'a/b/c'
			},
		]
	}
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.param('id').len))
	}
	report('param() hit, no escapes', sw.elapsed().nanoseconds() / iters)
	sw2 := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.param('slug').len))
	}
	report('param() hit, %20 decoded', sw2.elapsed().nanoseconds() / iters)
	sw3 := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.param('missing').len))
	}
	return report('param() miss', sw3.elapsed().nanoseconds() / iters)
}

// StateUser is the value the state benchmark stores; the lookup compares the
// type tag, so the concrete type does not matter.
struct StateUser {
	name string
}

fn bench_state() !i64 {
	mut c := &vix.Ctx{}
	value := &StateUser{ name: 'ann' }
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.set('user', value)
		got := c.get[StateUser]('user')!
		s.add(i64(got.name.len))
	}
	return report('set() + get[StateUser]()', sw.elapsed().nanoseconds() / iters)
}

// bench_headers measures the two response header forms: the enum one compares
// the value against the transport headers and `Content-Type`, the custom one
// folds the name case-insensitively for each of them.
fn bench_headers() i64 {
	mut c := &vix.Ctx{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.append_header(.etag, 'W/"abc"') or {}
		c.resp_headers.clear()
	}
	report('append_header(.etag)', sw.elapsed().nanoseconds() / iters)
	sw2 := time.new_stopwatch()
	for _ in 0 .. iters {
		c.append_header_custom('X-Plug-1', '1') or {}
		c.resp_headers.clear()
	}
	return report('append_header_custom()', sw2.elapsed().nanoseconds() / iters)
}

fn main() {
	println('sizeof(Ctx) = ${sizeof(vix.Ctx)} B, sizeof(Response) = ${sizeof(vix.Response)} B')
	bench_alloc()
	bench_reset_empty()
	bench_reset_filled()
	bench_param()
	bench_state()!
	bench_headers()
}
