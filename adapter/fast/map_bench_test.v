module fast

import fasthttp
import os
import time
import vix

// Micro-benchmark for the request mapping: a POST with twenty headers and a body,
// parsed once, mapped into one reused RawRequest. It measures `map_request` only —
// no dispatch, no handler — and is gated behind VIX_BENCH so that `v test .` stays
// fast:
//
//	env VIX_BENCH=1 v -prod -stats test adapter/fast/map_bench_test.v
const map_bench_iters = 1_000_000

const map_bench_request = 'POST /api/v1/users/42?page=2&sort=name HTTP/1.1\r\n' +
	'Host: example\r\n' +
	'Accept: application/json\r\n' +
	'Accept-Encoding: gzip, deflate\r\n' +
	'Accept-Language: en-US\r\n' +
	'Authorization: Bearer token\r\n' +
	'Cache-Control: no-cache\r\n' +
	'Connection: keep-alive\r\n' +
	'Content-Type: application/json\r\n' +
	'Cookie: a=1; b=2\r\n' +
	'Origin: https://example.com\r\n' +
	'Referer: https://example.com/users\r\n' +
	'User-Agent: vix-bench\r\n' +
	'X-Probe-0: value-0\r\n' +
	'X-Probe-1: value-1\r\n' +
	'X-Probe-2: value-2\r\n' +
	'X-Probe-3: value-3\r\n' +
	'X-Probe-4: value-4\r\n' +
	'X-Probe-5: value-5\r\n' +
	'X-Probe-6: value-6\r\n' +
	'X-Probe-7: value-7\r\n' +
	'Content-Length: 13\r\n' +
	'\r\n' +
	'hello, world!'

fn test_map_request_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	req := fasthttp.decode_http_request(map_bench_request.bytes())!
	mut raw := vix.RawRequest{}
	// The first pass pays for the CPU frequency ramp, so the table is measured
	// twice and the second pass is the number that counts.
	for pass in 1 .. 3 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. map_bench_iters {
			map_request(mut raw, req, vix.Conn(unsafe { nil })) or {}
			sink += raw.path.len + raw.query.len + raw.headers.len + int(raw.body_length())
		}
		ns := sw.elapsed().nanoseconds() / map_bench_iters
		println('pass ${pass}: map_request ${ns:3d} ns/op (checksum ${sink})')
	}
}
