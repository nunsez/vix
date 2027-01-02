module vix

import io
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

// bench_adapter is a fake streaming transport: it hands the body over in
// `size`-byte pieces, which is what a socket adapter does and what the 1 KiB rows
// above cannot show, because a whole body in one piece measures the allocation
// overhead and not the copy.
struct BenchAdapter {
mut:
	data []u8
	pos  int
	size int
}

fn (mut r BenchAdapter) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	end := if r.pos + r.size < r.data.len { r.pos + r.size } else { r.data.len }
	n := copy(mut buf, r.data[r.pos..end])
	r.pos += n
	return n
}

// bench_body_64k measures a 64 KiB body as a streaming adapter delivers it.
// `length` is the announced `Content-Length`: positive for a body that declares
// its size, zero for a buffered body, negative for a chunked one that declares
// nothing. `piece` is how much the transport hands over per read.
//
// Three ways to consume the body are compared: the whole body as a string, the
// whole body as bytes through `io.read_all`, and a handler that never buffers it.
fn bench_body_64k(name string, length i64, piece int, read fn (mut Request) int) int {
	payload := []u8{len: 64 * 1024, init: u8(65)}
	mut adapter := BenchAdapter{
		data: payload
		size: piece
	}
	mut raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/b'.bytes()
	}
	streamed := length != 0
	if streamed {
		raw.source = Streaming{
			reader: &adapter
			length: length
		}
	} else {
		raw.source = Buffered{
			data: payload
		}
	}
	n := 20_000
	mut sink := 0
	// The rows allocate tens of kilobytes each; collecting first keeps one row from
	// paying for the garbage of the previous one.
	gc_collect()
	sw := time.new_stopwatch()
	for _ in 0 .. n {
		raw.body_taken = false
		if streamed {
			adapter.pos = 0
		}
		mut c := Ctx{
			req: Request{
				raw: raw
			}
		}
		sink += read(mut c.req)
	}
	report(name, sw.elapsed().nanoseconds(), n)
	return sink
}

// read_body_str_len reads the body as a string and returns its length.
fn read_body_str_len(mut r Request) int {
	return r.body_str() or { '' }.len
}

// read_body_all reads the body as bytes, which is what a handler that wants no
// copy of the string does.
fn read_body_all(mut r Request) int {
	mut reader := r.body_reader() or { return 0 }
	mut total := 0
	mut buf := []u8{len: 8 * 1024}
	for {
		n := reader.read(mut buf) or { break }
		if n == 0 {
			break
		}
		total += n
	}
	return total
}

// read_body_count consumes the body in chunks and keeps no copy of it, which is
// the shape a hashing or forwarding handler has.
fn read_body_count(mut r Request) int {
	mut reader := r.body_reader() or { return 0 }
	mut buf := []u8{len: 8 * 1024}
	mut total := 0
	for {
		n := reader.read(mut buf) or { break }
		if n == 0 {
			break
		}
		total += n
	}
	return total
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

// bench_headers_block builds the 20-header block the header rows use: the
// short lines a browser sends, so a lookup that walks the block has real work.
fn bench_headers_block() []u8 {
	mut out := []u8{}
	for i in 0 .. 20 {
		out << 'X-Probe-${i}: value-${i}\r\n'.bytes()
	}
	return out
}

// bench_header_row prices one lookup on a 20-header block and reports both the
// time and the heap delta: the point of the borrowed lookup is the second
// number, because the materialized form copies every key and value.
fn bench_header_row(name string, key string) int {
	n := 100_000
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    '/probe'.bytes()
		headers: bench_headers_block()
	}
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. n {
		sink += c.req.header_custom(key).len
	}
	elapsed := sw.elapsed().nanoseconds()
	after := gc_heap_usage().total_bytes
	println('${name}: ${f64(elapsed) / f64(n):.1f} ns/op, ${f64(after - before) / f64(n):.1f} B/op')
	return sink
}

// bench_int_row prices a strict integer accessor and reports the heap delta:
// the point of parsing raw bytes directly is the second number.
fn bench_int_row(name string, f fn (mut Ctx) int) int {
	n := 100_000
	mut c := bench_fixture()
	c.req.params = [
		ParamKV{
			key:   'id'
			value: '42'
		},
	]
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. n {
		sink += f(mut c)
	}
	elapsed := sw.elapsed().nanoseconds()
	after := gc_heap_usage().total_bytes
	println('${name}: ${f64(elapsed) / f64(n):.1f} ns/op, ${f64(after - before) / f64(n):.1f} B/op')
	return sink
}

// bench_headers_first prices the one call that builds the full list, which is
// the cost the borrowed lookup avoids on a request that reads one header.
fn bench_headers_first() int {
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    '/probe'.bytes()
		headers: bench_headers_block()
	}
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	n := c.req.headers().len
	after := gc_heap_usage().total_bytes
	println('headers first materialization (${n} headers): ${after - before} B')
	return n
}

// bench_headers_materialized_row is the rejected design: split the whole block
// into []HeaderKV on every request and look the name up there. It is the shape
// the borrowed lookup replaced, kept so the trade is measured, not argued.
fn bench_headers_materialized_row(name string, key string) int {
	n := 100_000
	raw := &RawRequest{
		method:  'GET'.bytes()
		path:    '/probe'.bytes()
		headers: bench_headers_block()
	}
	mut c := Ctx{
		req: Request{
			raw: raw
		}
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. n {
		c.req.headers.clear()
		c.req.headers_ready = false
		c.req.materialize_headers()
		for h in c.req.headers {
			if h.key == key {
				sink += h.value.len
				break
			}
		}
	}
	elapsed := sw.elapsed().nanoseconds()
	after := gc_heap_usage().total_bytes
	println('${name}: ${f64(elapsed) / f64(n):.1f} ns/op, ${f64(after - before) / f64(n):.1f} B/op')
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
	checksum += bench_int_row('query_i32 hit', fn (mut c Ctx) int {
		return int(c.req.query_i32('c') or { 0 })
	})
	checksum += bench_int_row('query_i32 miss', fn (mut c Ctx) int {
		return int(c.req.query_i32('zz') or { 0 })
	})
	checksum += bench_int_row('query_i64 hit', fn (mut c Ctx) int {
		return int(c.req.query_i64('c') or { 0 })
	})
	checksum += bench_int_row('query_u32 hit', fn (mut c Ctx) int {
		return int(c.req.query_u32('c') or { 0 })
	})
	checksum += bench_int_row('query_u64 hit', fn (mut c Ctx) int {
		return int(c.req.query_u64('c') or { 0 })
	})
	checksum += bench_int_row('query_f32 hit', fn (mut c Ctx) int {
		return int(c.req.query_f32('c') or { 0 })
	})
	checksum += bench_int_row('query_f64 hit', fn (mut c Ctx) int {
		return int(c.req.query_f64('c') or { 0 })
	})
	checksum += bench_int_row('param_i32 hit', fn (mut c Ctx) int {
		return int(c.req.param_i32('id') or { 0 })
	})
	checksum += bench_run('query_string', fn (mut c Ctx) int {
		return c.req.query_string().len
	})
	checksum += bench_run('header hit (borrowed)', fn (mut c Ctx) int {
		return c.req.header_custom('x-token').len
	})
	checksum += bench_run('header miss (borrowed)', fn (mut c Ctx) int {
		return c.req.header_custom('x-missing').len
	})
	checksum += bench_run('headers (materialized)', fn (mut c Ctx) int {
		return c.req.headers().len
	})
	checksum += bench_run('header hit (materialized list)', fn (mut c Ctx) int {
		c.req.headers()
		return c.req.header_custom('x-token').len
	})
	checksum += bench_header_row('header borrowed, 20-header block, 1st', 'X-Probe-0')
	checksum += bench_header_row('header borrowed, 20-header block, 16th', 'X-Probe-15')
	checksum += bench_header_row('header borrowed, 20-header block, miss', 'X-Missing')
	checksum += bench_headers_first()
	checksum += bench_headers_materialized_row('REJECTED materialize headers, 20-header block, 16th',
		'X-Probe-15')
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
	checksum += bench_body_64k('body_str buffered 64 KiB', 0, 0, read_body_str_len)
	checksum += bench_body_64k('body_str streamed 64 KiB, 4 KiB pieces', 64 * 1024, 4 * 1024,
		read_body_str_len)
	checksum += bench_body_64k('body_str streamed 64 KiB, 1 piece', 64 * 1024, 64 * 1024,
		read_body_str_len)
	checksum += bench_body_64k('body_str chunked 64 KiB, 4 KiB pieces', -1, 4 * 1024,
		read_body_str_len)
	checksum += bench_body_64k('body_str chunked 64 KiB, 1 piece', -1, 64 * 1024,
		read_body_str_len)
	checksum += bench_body_64k('body_reader+read_all streamed 64 KiB', 64 * 1024, 4 * 1024,
		read_body_all)
	checksum += bench_body_64k('body_reader+count streamed 64 KiB', 64 * 1024, 4 * 1024,
		read_body_count)
	println('checksum: ${checksum}')
}
