module vix

import io
import json2
import os
import time

// Micro-benchmark for `Request.json`. It is gated behind VIX_BENCH so that
// `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test json_bench_test.v
const json_bench_body = '{"name":"ada","age":36,"email":"ada@example.com","tags":["math","code"],"active":true}'

// JsonBenchUser is the decoded shape; the row prices a struct a handler would
// decode, not a scalar.
struct JsonBenchUser {
	name   string
	age    int
	email  string
	tags   []string
	active bool
}

// JsonBenchReader hands a streamed body over in fixed-size pieces.
struct JsonBenchReader {
mut:
	data []u8
	pos  int
	size int
}

fn (mut r JsonBenchReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	end := if r.pos + r.size < r.data.len { r.pos + r.size } else { r.data.len }
	n := copy(mut buf, r.data[r.pos..end])
	r.pos += n
	return n
}

// JsonBenchRow is one measured loop: the time, the heap delta and a value the
// caller folds into a sink, so the optimizer cannot drop the work.
struct JsonBenchRow {
	ns      i64
	bytes   u64
	sink    int
	decoded int
}

fn json_bench_hand(mut raw &RawRequest, n int) JsonBenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	mut decoded := 0
	for _ in 0 .. n {
		raw.body_taken = false
		mut c := Ctx{
			req: Request{
				raw: raw
			}
		}
		body := c.req.body_str() or { continue }
		user := json2.decode[JsonBenchUser](body) or { continue }
		decoded++
		sink += user.age
	}
	after := gc_heap_usage().total_bytes
	return JsonBenchRow{
		ns:      sw.elapsed().nanoseconds()
		bytes:   u64(after - before)
		sink:    sink
		decoded: decoded
	}
}

fn json_bench_accessor(mut raw &RawRequest, n int) JsonBenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	mut decoded := 0
	for _ in 0 .. n {
		raw.body_taken = false
		mut c := Ctx{
			req: Request{
				raw: raw
			}
		}
		user := c.req.json[JsonBenchUser]() or { continue }
		decoded++
		sink += user.age
	}
	after := gc_heap_usage().total_bytes
	return JsonBenchRow{
		ns:      sw.elapsed().nanoseconds()
		bytes:   u64(after - before)
		sink:    sink
		decoded: decoded
	}
}

fn json_bench_streamed(mut raw &RawRequest, payload []u8, n int) JsonBenchRow {
	mut reader := &JsonBenchReader{
		data: payload
		size: 8
	}
	raw.source = Streaming{
		reader: reader
		length: payload.len
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	mut decoded := 0
	for _ in 0 .. n {
		raw.body_taken = false
		raw.body_complete = false
		raw.body_read = 0
		reader.pos = 0
		mut c := Ctx{
			req: Request{
				raw: raw
			}
		}
		user := c.req.json[JsonBenchUser]() or { continue }
		decoded++
		sink += user.age
	}
	after := gc_heap_usage().total_bytes
	return JsonBenchRow{
		ns:      sw.elapsed().nanoseconds()
		bytes:   u64(after - before)
		sink:    sink
		decoded: decoded
	}
}

fn json_bench_report(name string, row JsonBenchRow, n int) {
	println('${name}: ${f64(row.ns) / f64(n):.1f} ns/op, ${f64(row.bytes) / f64(n):.1f} B/op')
}

fn test_json_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	payload := json_bench_body.bytes()
	n := 50_000
	mut sink := 0

	// One warm pass, so the decoder's field-info cache is built before the rows
	// are timed and none of them pays for it.
	for _ in 0 .. 100 {
		user := json2.decode[JsonBenchUser](json_bench_body) or { continue }
		sink += user.age
	}

	mut raw := &RawRequest{
		method: 'POST'.bytes()
		path:   '/users'.bytes()
		source: Buffered{
			data: payload
		}
	}
	// Every row runs twice and only the second pass is reported. The first timed
	// loop after the process starts is about twice as slow whatever it measures —
	// a page-fault or frequency ramp, not the code — and a single pass per row
	// would report that effect as the difference between the rows.
	json_bench_hand(mut raw, n)
	row := json_bench_hand(mut raw, n)
	sink += row.sink
	json_bench_report('json2.decode(body_str()), buffered', row, n)

	json_bench_accessor(mut raw, n)
	row_accessor := json_bench_accessor(mut raw, n)
	sink += row_accessor.sink
	json_bench_report('Request.json, buffered', row_accessor, n)

	json_bench_streamed(mut raw, payload, n)
	row_streamed := json_bench_streamed(mut raw, payload, n)
	sink += row_streamed.sink
	json_bench_report('Request.json, streamed 8 B pieces', row_streamed, n)

	assert sink > 0
	// A row that silently stopped decoding would still report a time; the count
	// makes the measurement answer for itself.
	assert row.decoded == n, 'the hand-written row decoded ${row.decoded} of ${n} bodies'
	assert row_accessor.decoded == n, 'the accessor row decoded ${row_accessor.decoded} of ${n}'
	assert row_streamed.decoded == n, 'the streamed row decoded ${row_streamed.decoded} of ${n}'
}
