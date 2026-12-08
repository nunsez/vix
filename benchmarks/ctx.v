module main

import os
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
		s.add(i64(c.req.params.len) + 1)
	}
	return report('&Ctx{}', sw.elapsed().nanoseconds() / iters)
}

fn bench_reset_empty() i64 {
	mut c := &vix.Ctx{}
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.reset()
		s.add(i64(c.req.params.len) + 1)
	}
	return report('reset() (empty)', sw.elapsed().nanoseconds() / iters)
}

fn bench_reset_filled() i64 {
	mut c := &vix.Ctx{}
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.req.params << vix.ParamKV{
			key:   'id'
			value: '42'
		}
		c.req.params << vix.ParamKV{
			key:   'slug'
			value: 'hello'
		}
		c.req.state << vix.StateKV{
			key:   'user'
			typ:   'main.User'
			value: unsafe { nil }
		}
		c.reset()
		s.add(i64(c.req.params.len) + 1)
	}
	return report('fill 2 params + 1 state + reset', sw.elapsed().nanoseconds() / iters)
}

fn bench_param() i64 {
	mut c := &vix.Ctx{
		req: vix.Request{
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
	}
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.req.param('id').len))
	}
	report('param() hit, no escapes', sw.elapsed().nanoseconds() / iters)
	sw2 := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.req.param('slug').len))
	}
	report('param() hit, %20 decoded', sw2.elapsed().nanoseconds() / iters)
	sw3 := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.req.param('missing').len))
	}
	return report('param() miss', sw3.elapsed().nanoseconds() / iters)
}

// StateUser is the value the state benchmark stores; the lookup compares the
// type tag, so the concrete type does not matter. It is also the app struct of
// the accessor benchmark, which is why it is `@[heap]`.
@[heap]
struct StateUser {
	name string
}

fn bench_state() !i64 {
	mut c := &vix.Ctx{}
	value := &StateUser{ name: 'ann' }
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.req.set('user', value)
		got := c.req.get[StateUser]('user')!
		s.add(i64(got.name.len))
	}
	return report('set() + get[StateUser]()', sw.elapsed().nanoseconds() / iters)
}

// bench_app measures the app accessor a handler calls: the context stores the
// `App` pointer and the user's struct is one field away, so the accessor pays one
// load more than the plain cast it replaced.
fn bench_app() !i64 {
	state := &StateUser{ name: 'ann' }
	app := vix.new(state)
	mut c := vix.Ctx{}
	app.serve_into(mut c, &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/'.bytes()
	})
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(i64(c.app[StateUser]().name.len))
	}
	return report('app[StateUser]()', sw.elapsed().nanoseconds() / iters)
}

// bench_headers measures the two response header forms: the enum one compares
// the value against the transport headers and `Content-Type`, the custom one
// folds the name case-insensitively for each of them.
fn bench_headers() i64 {
	mut c := &vix.Ctx{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		c.resp.append_header(.etag, 'W/"abc"') or {}
		c.resp.headers.clear()
	}
	report('append_header(.etag)', sw.elapsed().nanoseconds() / iters)
	sw2 := time.new_stopwatch()
	for _ in 0 .. iters {
		c.resp.append_header_custom('X-Plug-1', '1') or {}
		c.resp.headers.clear()
	}
	return report('append_header_custom()', sw2.elapsed().nanoseconds() / iters)
}

// valid_header_contains is the shipped response-header validation: four
// single-byte searches, which the compiler turns into memchr.
@[noinline]
fn valid_header_contains(name string, value string) bool {
	return !name.contains('\r') && !name.contains('\n') && !value.contains('\r')
		&& !value.contains('\n')
}

// valid_header_onepass is the rejected variant: two scalar loops that check both
// bytes in one pass. It wins on a one-byte value and loses on every longer one,
// which is why the shipped version uses the searches.
@[noinline]
fn valid_header_onepass(name string, value string) bool {
	for i in 0 .. name.len {
		if name[i] == `\r` || name[i] == `\n` {
			return false
		}
	}
	for i in 0 .. value.len {
		if value[i] == `\r` || value[i] == `\n` {
			return false
		}
	}
	return true
}

fn bench_valid(label string, f fn (string, string) bool, name string, value string) i64 {
	mut s := Sink{}
	// The value changes between iterations, so the compiler cannot hoist the call
	// out of the loop and report 0 ns/op.
	variants := [value, value + ' ', value + '  ']
	sw := time.new_stopwatch()
	for i in 0 .. iters {
		if f(name, variants[i % 3]) {
			s.add(1)
		}
	}
	report(label, sw.elapsed().nanoseconds() / iters)
	return s.total
}

// bench_validation compares the two validation shapes over the value sizes a
// response actually carries: a 1-byte value, a session cookie, and a CSP.
fn bench_validation() {
	// The lengths come from a runtime value, otherwise the compiler proves the
	// strings hold no line break and deletes the loops.
	k := os.args.len
	one := '1'.repeat(k)
	cookie := 'sid=abc123; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600'.repeat(k)
	csp := ('default-src ' + "'self' ".repeat(40)).repeat(k)
	mut sink := Sink{}
	sink.add(bench_valid('valid contains, 1 B', valid_header_contains, 'X-Plug-1', one))
	sink.add(bench_valid('valid onepass, 1 B', valid_header_onepass, 'X-Plug-1', one))
	sink.add(bench_valid('valid contains, cookie', valid_header_contains, 'Set-Cookie', cookie))
	sink.add(bench_valid('valid onepass, cookie', valid_header_onepass, 'Set-Cookie', cookie))
	sink.add(bench_valid('valid contains, CSP', valid_header_contains, 'Content-Security-Policy', csp))
	sink.add(bench_valid('valid onepass, CSP', valid_header_onepass, 'Content-Security-Policy', csp))
	println('sink ${sink.total}')
}

fn main() {
	println('sizeof(Ctx) = ${sizeof(vix.Ctx)} B, sizeof(Request) = ${sizeof(vix.Request)} B, sizeof(Response) = ${sizeof(vix.Response)} B, sizeof(Reply) = ${sizeof(vix.Reply)} B')
	bench_alloc()
	bench_reset_empty()
	bench_reset_filled()
	bench_param()
	bench_state()!
	bench_app()!
	bench_headers()
	bench_validation()
}
