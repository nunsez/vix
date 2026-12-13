module viper

import fasthttp
import os
import time
import vix

// Micro-benchmark for the request parser. It measures `parse_request` alone — no
// connection, no dispatch — over three shapes: the smallest request a client sends,
// a browser request of about 500 bytes with ten headers, and the 22-header request
// the `fasthttp` mapping benchmark uses, which is the worst case of the per-line
// work. The parse fills one reused `RawRequest`, so the number is the parser and not
// the allocator. `bench_fasthttp` measures the parser viper replaces on the same
// bytes; it goes away with `adapter/fast` (13.4). Both are gated behind VIX_BENCH so
// that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test viper/parse_bench_test.v
const bench_iters = 1_000_000

// bench_limits is the default budget of an application, resolved.
fn bench_limits() vix.Limits {
	return vix.Limits{
		max_body_size:    1 << 20
		max_header_count: 100
		max_header_size:  64 << 10
	}
}

const bench_minimal = 'GET / HTTP/1.1\r\nHost: example.com\r\n\r\n'

const bench_browser = 'GET /assets/app.4f2c1d.css?v=2 HTTP/1.1\r\n' +
	'Host: example.com\r\n' +
	'Connection: keep-alive\r\n' +
	'sec-ch-ua: "Chromium";v="120", "Not:A-Brand";v="99"\r\n' +
	'Accept: text/css,*/*;q=0.1\r\n' +
	'Accept-Encoding: gzip, deflate, br\r\n' +
	'Accept-Language: en-US,en;q=0.9\r\n' +
	'Cookie: session=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiI0MiJ9.x; theme=dark\r\n' +
	'User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36\r\n' +
	'Referer: https://example.com/index.html\r\n' +
	'If-None-Match: "d3f1a0b9c2e4"\r\n' +
	'\r\n'

const bench_many_headers = 'POST /api/v1/users/42?page=2&sort=name HTTP/1.1\r\n' +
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

// bench_parse measures one fixture. The first pass pays for the CPU frequency ramp,
// so the table is measured four times and the last passes are the number that counts.
fn bench_parse(name string, text string) {
	buf := text.bytes()
	mut raw := vix.RawRequest{}
	parse_request(buf, mut raw, bench_limits()) or { panic('the fixture is malformed: ${err}') }
	for pass in 1 .. 5 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. bench_iters {
			consumed := parse_request(buf, mut raw, bench_limits()) or { 0 }
			sink += consumed + raw.path.len + raw.query.len + raw.headers.len
		}
		ns := sw.elapsed().nanoseconds() / bench_iters
		println('${name} pass ${pass}: ${ns:3d} ns/op (${buf.len} B, ${raw.header_count} headers, checksum ${sink})')
	}
}

// bench_fasthttp measures the `fasthttp` parser on the same bytes.
fn bench_fasthttp(name string, text string) {
	buf := text.bytes()
	for pass in 1 .. 5 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. bench_iters {
			req := fasthttp.decode_http_request(buf) or { continue }
			sink += req.path.len + req.header_fields.len
		}
		ns := sw.elapsed().nanoseconds() / bench_iters
		println('${name} fasthttp pass ${pass}: ${ns:3d} ns/op (${buf.len} B, checksum ${sink})')
	}
}

fn test_parse_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	bench_parse('minimal     ', bench_minimal)
	bench_parse('browser     ', bench_browser)
	bench_parse('22 headers  ', bench_many_headers)
	bench_fasthttp('minimal     ', bench_minimal)
	bench_fasthttp('browser     ', bench_browser)
	bench_fasthttp('22 headers  ', bench_many_headers)
}
