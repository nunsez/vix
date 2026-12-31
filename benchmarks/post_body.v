module main

import time
import vix
import vix.http1
import wire

// Body-upload benchmark: a keep-alive connection posts a fixed body to a route
// that returns a borrowed view of it, so the row measures the transport's read
// buffer growth, body validation and write path without a parser or handler copy.
// The body sizes match the arena corpus: ~13 KiB average JSON and the 100 KiB
// `8gbit` upload. The first pass is discarded because it pays for the CPU
// frequency ramp.
//
//	v -prod run benchmarks/post_body.v
const post_iters = 2_000

const post_sizes = [13_306, 100 * 1024]!

@[heap]
struct State {}

fn echo_view(mut c vix.Ctx) ! {
	body := c.req.body_bytes()!
	c.resp.bytes_view(body)
}

fn build() !&vix.App {
	app := vix.new(&State{})
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn (mut r vix.Router) ! {
		r.post('/echo-view', echo_view)!
	})!
	return app
}

fn post_request(body []u8) []u8 {
	head := 'POST /echo-view HTTP/1.1\r\nHost: localhost\r\nContent-Length: ${body.len}\r\n\r\n'.bytes()
	mut request := []u8{cap: head.len + body.len}
	request << head
	request << body
	return request
}

fn run() ! {
	mut app := build()!
	addr := wire.free_addr()!
	mut done := chan string{}
	spawn fn [mut app, addr, done] () {
		mut message := ''
		app.run(http1.new(listen: wire.listen(addr))) or { message = err.msg() }
		done <- message
	}()
	wire.wait_listening(addr, 5 * time.second)!
	mut conn := wire.dial(addr, 5 * time.second)!
	defer {
		conn.close() or {}
		app.stop() or {}
		_ := <-done
	}
	for size in post_sizes {
		body := []u8{len: size, init: u8(97)}
		request := post_request(body)
		// Warm the connection and the lane pool before measuring.
		for _ in 0 .. 100 {
			reply := conn.do_raw(request)!
			if reply.status != 200 || reply.body_len != size {
				return error('warmup failed for ${size} B')
			}
		}
		mut best_ns := i64(1 << 62)
		for pass in 1 .. 4 {
			sw := time.new_stopwatch()
			for _ in 0 .. post_iters {
				reply := conn.do_raw(request)!
				if reply.status != 200 || reply.body_len != size {
					return error('expected 200 with ${size} body bytes, got ${reply.status} with ${reply.body_len}')
				}
			}
			ns := sw.elapsed().nanoseconds() / post_iters
			if pass > 1 && ns < best_ns {
				best_ns = ns
			}
		}
		per_second := if best_ns > 0 { 1_000_000_000 / best_ns } else { 0 }
		println('POST /echo-view ${size:6d} B  ${best_ns:7d} ns/op  ${per_second:7d} req/s')
	}
}

fn main() {
	run() or { panic(err) }
}
