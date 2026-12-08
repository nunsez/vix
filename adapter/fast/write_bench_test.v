module fast

import os
import time
import vix

// Micro-benchmark for the response serializer: one 200 response with a body and a
// single header, written into a reused output buffer, so the measurement is the
// serialization only — no dispatch, no allocation for the buffer. It is gated
// behind VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test adapter/fast/write_bench_test.v
const write_bench_iters = 1_000_000

fn test_write_response_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	response := vix.text('hello, world')
	method := 'GET'.bytes()
	mut out := []u8{cap: 256}
	// The first pass pays for the CPU frequency ramp, so the table is measured
	// twice and the second pass is the number that counts.
	for pass in 1 .. 3 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. write_bench_iters {
			out.clear()
			write_response(mut out, response, method)
			sink += out.len
		}
		ns := sw.elapsed().nanoseconds() / write_bench_iters
		sw2 := time.new_stopwatch()
		for _ in 0 .. write_bench_iters {
			out.clear()
			write_response_interpolated(mut out, response, method)
			sink += out.len
		}
		rejected := sw2.elapsed().nanoseconds() / write_bench_iters
		println('pass ${pass}: write_response ${ns:3d} ns/op, rejected: interpolated ${rejected:3d} ns/op (checksum ${sink})')
	}
}

// write_response_interpolated is the rejected shape, kept next to the accepted one
// so the comparison stays reproducible and a regression shows up as the two rows
// converging. It builds the status line, every header and the length as
// interpolated strings, so each part is allocated before it is copied into `out`.
fn write_response_interpolated(mut out []u8, response vix.Response, method []u8) {
	mut status := response.status
	mut body := ''
	match response.body {
		vix.Text {
			body = response.body.value
		}
		vix.File {
			status = 501
			body = 'file responses are not implemented by the fasthttp adapter yet'
		}
		vix.Stream {
			status = 501
			body = 'stream responses are not implemented by the fasthttp adapter yet'
		}
	}
	bodyless := status == 204 || status == 304
	out << 'HTTP/1.1 ${status} ${reason(status)}\r\n'.bytes()
	for header in response.headers {
		if !valid_header(header.key, header.value) || transport_header(header.key) {
			continue
		}
		out << '${header.key}: ${header.value}\r\n'.bytes()
	}
	if !bodyless {
		out << 'Content-Length: ${body.len}\r\n'.bytes()
	}
	out << '\r\n'.bytes()
	if !bodyless && !is_head(method) {
		out << body.bytes()
	}
}
