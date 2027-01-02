module kit

import os
import time
import vix

// Micro-benchmark for the response serializer: one 200 response with a body and a
// single header, written into a reused output buffer, so the measurement is the
// serialization only — no dispatch, no allocation for the buffer. It is gated
// behind VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test adapter/kit/write_bench_test.v
const write_bench_iters = 1_000_000

fn test_write_response_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut c := vix.Ctx{}
	c.resp.append_header_custom('X-Trace', 'abc')!
	c.resp.text('hello, world')
	method := 'GET'.bytes()
	mut out := []u8{cap: 256}
	// The first pass pays for the CPU frequency ramp, so the table is measured
	// twice and the second pass is the number that counts.
	for pass in 1 .. 3 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. write_bench_iters {
			out.clear()
			write_response(mut out, &c, method)
			sink += out.len
		}
		ns := sw.elapsed().nanoseconds() / write_bench_iters
		sw2 := time.new_stopwatch()
		for _ in 0 .. write_bench_iters {
			out.clear()
			write_response_interpolated(mut out, &c, method)
			sink += out.len
		}
		rejected := sw2.elapsed().nanoseconds() / write_bench_iters
		println('pass ${pass}: write_response ${ns:3d} ns/op, rejected: interpolated ${rejected:3d} ns/op (checksum ${sink})')
	}
}

// test_write_response_dated_bench measures the cost of the transport `Date` line
// on top of the same response. The first pass pays for the CPU frequency ramp, so
// the table is measured twice and the second pass is the number that counts.
fn test_write_response_dated_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut c := vix.Ctx{}
	c.resp.append_header_custom('X-Trace', 'abc')!
	c.resp.text('hello, world')
	method := 'GET'.bytes()
	date := 'Date: Tue, 14 Nov 2023 22:13:20 GMT\r\n'
	mut out := []u8{cap: 256}
	for pass in 1 .. 3 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. write_bench_iters {
			out.clear()
			write_response(mut out, &c, method)
			sink += out.len
		}
		plain := sw.elapsed().nanoseconds() / write_bench_iters
		sw2 := time.new_stopwatch()
		for _ in 0 .. write_bench_iters {
			out.clear()
			write_response_dated(mut out, &c, method, date)
			sink += out.len
		}
		dated := sw2.elapsed().nanoseconds() / write_bench_iters
		println('pass ${pass}: plain ${plain:3d} ns/op, dated ${dated:3d} ns/op (checksum ${sink})')
	}
}

// write_response_interpolated is the rejected shape, kept next to the accepted one
// so the comparison stays reproducible and a regression shows up as the two rows
// converging. It builds the status line, every header and the length as
// interpolated strings, so each part is allocated before it is copied into `out`.
fn write_response_interpolated(mut out []u8, c &vix.Ctx, method []u8) {
	body := match c.resp.body {
		vix.Text { c.resp.body.value }
		else { '' }
	}
	status := c.resp.status
	bodyless := (status >= 100 && status < 200) || status == 204 || status == 205
		|| status == 304
	out << 'HTTP/1.1 ${status} ${reason(status)}\r\n'.bytes()
	out << c.resp.headers
	content_type := c.resp.content_type_or(c.resp.content_type)
	if content_type != '' {
		out << 'Content-Type: ${content_type}\r\n'.bytes()
	}
	if !bodyless {
		out << 'Content-Length: ${body.len}\r\n'.bytes()
	}
	out << '\r\n'.bytes()
	if !bodyless && !is_head(method) {
		out << body.bytes()
	}
}
