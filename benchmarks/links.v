module main

import time
import vix

// Benchmark of the link builders: `path_for` and the absolute `url_for` that puts
// the configured base URL in front of it. Two rows matter for each — a map built
// once, which is what the builder itself costs, and a map literal at the call
// site, which is what a handler actually pays. The last row is a hand-written
// concatenation of the same path, the alternative a user has without the helper.
//
//	v -prod run benchmarks/links.v

const iters = 500_000

const route_count = 100

const base_url = 'https://api.example.com'

// State is the app struct `vix.new` needs; the benchmark only builds links.
@[heap]
struct State {}

// Sink keeps the loop results alive so the compiler cannot drop a loop.
struct Sink {
mut:
	total i64
}

fn (mut s Sink) add(v int) {
	s.total += v
}

// report prints one measurement and returns its ns/op.
fn report(label string, ns i64) i64 {
	println('${label:-28s} ${ns:4d} ns/op')
	return ns
}

fn link_handler(mut c vix.Ctx) ! {
	c.resp.text('ok')
}

// link_app registers `route_count` routes whose last segment differs, so the
// lookup is a map read over a table of a realistic size.
fn link_app() !&vix.App {
	app := vix.new(&State{}).configure(base_url: base_url)
	app.routes(fn (mut r vix.Router) ! {
		for i in 0 .. route_count {
			r.get('/users/{id}/posts/{post}/x${i}', link_handler, name: 'r${i}')!
		}
	})!
	return app
}

fn bench_path_reused_map(app &vix.App, params map[string]string) !i64 {
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(app.path_for('r50', params)!.len)
	}
	return report('path_for (map reused)', sw.elapsed().nanoseconds() / iters)
}

fn bench_path_map_literal(app &vix.App) !i64 {
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(app.path_for('r50', {
			'id':   '42'
			'post': 'a b'
		})!.len)
	}
	return report('path_for (map literal)', sw.elapsed().nanoseconds() / iters)
}

// bench_ctx_path is the handler-side call: the context reaches the app, so a
// plain named handler needs no captured pointer.
fn bench_ctx_path(app &vix.App) !i64 {
	mut c := vix.Ctx{}
	app.serve_into(mut c, &vix.RawRequest{
		method: 'GET'.bytes()
		path:   '/'.bytes()
	})
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(c.path_for('r50', {
			'id':   '42'
			'post': 'a b'
		})!.len)
	}
	return report('c.path_for (map literal)', sw.elapsed().nanoseconds() / iters)
}

fn bench_url_map_literal(app &vix.App) !i64 {
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add(app.url_for('r50', {
			'id':   '42'
			'post': 'a b'
		})!.len)
	}
	return report('url_for (map literal)', sw.elapsed().nanoseconds() / iters)
}

fn bench_concat(params map[string]string) i64 {
	mut s := Sink{}
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		s.add((base_url + '/users/' + params['id'] + '/posts/' + params['post'] + '/x50').len)
	}
	return report('hand-written concat', sw.elapsed().nanoseconds() / iters)
}

fn main() {
	app := link_app()!
	params := {
		'id':   '42'
		'post': 'a b'
	}
	if app.path_for('r50', params)! != '/users/42/posts/a%20b/x50' {
		panic('path_for returned an unexpected path')
	}
	if app.url_for('r50', params)! != '${base_url}/users/42/posts/a%20b/x50' {
		panic('url_for returned an unexpected URL')
	}
	// Two passes: the first pays for the CPU frequency ramp, so only the second
	// is reported.
	mut second := [i64(0), i64(0), i64(0), i64(0), i64(0)]
	for pass in 0 .. 2 {
		reused := bench_path_reused_map(app, params)!
		literal := bench_path_map_literal(app)!
		ctx_path := bench_ctx_path(app)!
		absolute := bench_url_map_literal(app)!
		concat := bench_concat(params)
		if pass == 1 {
			second = [reused, literal, ctx_path, absolute, concat]
		}
	}
	for row in second {
		if row <= 0 {
			panic('a benchmark row measured zero')
		}
	}
}
