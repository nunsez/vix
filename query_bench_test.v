module vix

import net.urllib
import os
import time

// Micro-benchmark for the accessors on the request path. It is gated behind
// VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod test query_bench_test.v
const bench_query = 'a=1&b=two%20words&c=3&d=%2Fpath&e=hello'

const bench_headers = 'Host: example.com\r\nAccept: text/html\r\nCookie: a=1; b=2\r\nX-Token: t\r\n'

fn bench_fixture() Ctx {
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    '/a/b/c'.bytes()
		query:   bench_query.bytes()
		headers: bench_headers.bytes()
		source:  BodySource(Buffered{
			data: 'hello world'.bytes()
		})
	}
	return Ctx{
		req: Request{
			raw: raw
		}
	}
}

fn bench_iters() int {
	return 1_000_000
}

fn report(name string, total_ns i64, n int) {
	println('${name}: ${f64(total_ns) / f64(n):.1f} ns/op')
}

// bench_body_read measures the first read of a body, which is the copy a handler
// pays. The context is rebuilt per iteration so the copy stays inside the loop,
// and the one-shot flag is re-armed the way the dispatcher does it for a reused
// request.
fn bench_body_read(name string, streamed bool) int {
	payload := []u8{len: 1024, init: u8(65)}
	mut slice := SliceReader{
		data: payload
	}
	mut raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/b'.bytes()
	}
	if streamed {
		raw.source = Streaming{
			reader: &slice
			length: payload.len
		}
	} else {
		raw.source = Buffered{
			data: payload
		}
	}
	n := 100_000
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. n {
		raw.body_taken = false
		if streamed {
			slice.pos = 0
		}
		mut c := Ctx{
			req: Request{
				raw: raw
			}
		}
		sink += c.req.body_str() or { '' }.len
	}
	report(name, sw.elapsed().nanoseconds(), n)
	return sink
}

// bench_run returns a checksum so that the measured loop is not optimized away.
fn bench_run(name string, f fn (mut Ctx) int) int {
	n := bench_iters()
	mut c := bench_fixture()
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. n {
		sink += f(mut c)
	}
	report(name, sw.elapsed().nanoseconds(), n)
	return sink
}

// bench_materialize is the rejected design: split the whole query into
// []ParamKV on every request.
fn bench_materialize(raw []u8) []ParamKV {
	mut out := []ParamKV{cap: 8}
	mut i := 0
	for i < raw.len {
		start := i
		mut eq := -1
		for i < raw.len && raw[i] != `&` {
			if raw[i] == `=` && eq < 0 {
				eq = i
			}
			i++
		}
		key_end := if eq < 0 { i } else { eq }
		if key_end > start {
			out << ParamKV{
				key:   raw[start..key_end].bytestr()
				value: if eq < 0 { '' } else { raw[eq + 1..i].bytestr() }
			}
		}
		if i < raw.len {
			i++
		}
	}
	return out
}

fn test_query_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut checksum := 0
	checksum += bench_run('query hit (3rd of 5 pairs)', fn (mut c Ctx) int {
		return c.req.query('c').len
	})
	checksum += bench_run('query miss (5 pairs)', fn (mut c Ctx) int {
		return c.req.query('zz').len
	})
	checksum += bench_run('query_string', fn (mut c Ctx) int {
		return c.req.query_string().len
	})
	checksum += bench_run('header hit (materialized)', fn (mut c Ctx) int {
		return c.req.header_custom('x-token').len
	})
	checksum += bench_run('path cached', fn (mut c Ctx) int {
		return c.req.path().len
	})
	checksum += bench_run('body_str cached', fn (mut c Ctx) int {
		return c.req.body_str()!.len
	})
	checksum += bench_run('REJECTED materialize []ParamKV', fn (mut c Ctx) int {
		return bench_materialize(c.req.raw.query).len
	})
	checksum += bench_run('REJECTED urllib.parse_query', fn (mut c Ctx) int {
		v := urllib.parse_query(c.req.raw.query.bytestr()) or { return 0 }
		return v.len
	})
	checksum += bench_body_read('body_str buffered 1 KiB', false)
	checksum += bench_body_read('body_str streamed 1 KiB', true)
	println('checksum: ${checksum}')
}
