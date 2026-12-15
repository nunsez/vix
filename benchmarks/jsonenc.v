module main

import json2
import time
import vix

// Encoder comparison for JSON responses: `json2.encode`, `json2.encode_append`
// into a reused buffer, the `bytestr()` copy the old `Response.body` assignment
// paid, and `Response.json`, which encodes into the response's reusable buffer.
//
//	v -prod run benchmarks/jsonenc.v

// JsonBenchUser is the small DTO shape a handler commonly returns.
struct JsonBenchUser {
	name   string
	age    int
	email  string
	tags   []string
	active bool
}

// JsonBenchRating is the nested object of one catalogue item.
struct JsonBenchRating {
	score int
	count int
}

// JsonBenchItem is one element of the page shape, close to the HttpArena
// `json` profile's dataset.
struct JsonBenchItem {
	id       int
	name     string
	category string
	price    int
	quantity int
	active   bool
	tags     []string
	rating   JsonBenchRating
}

// JsonBenchPage is the 50-item response the page row encodes.
struct JsonBenchPage {
	items []JsonBenchItem
}

// JsonEncBenchRow is one measured encoder: the time, the allocated bytes and a
// checksum so the optimizer cannot remove the work.
struct JsonEncBenchRow {
	ns    i64
	bytes u64
	sink  int
}

// jsonenc_bench_user builds the small fixture.
fn jsonenc_bench_user() JsonBenchUser {
	return JsonBenchUser{
		name:   'ada lovelace'
		age:    36
		email:  'ada@example.com'
		tags:   ['math', 'code', 'analytical-engine']
		active: true
	}
}

// jsonenc_bench_page builds the 50-item fixture with varying values.
fn jsonenc_bench_page() JsonBenchPage {
	mut items := []JsonBenchItem{cap: 50}
	for i in 0 .. 50 {
		items << JsonBenchItem{
			id:       i + 1
			name:     'Item ${i + 1}'
			category: 'cat-${i % 11}'
			price:    100 + i * 37 % 900
			quantity: i % 97
			active:   i % 3 != 0
			tags:     ['tag-${i % 7}', 'tag-${i % 13}', 'tag-${i % 5}']
			rating:   JsonBenchRating{
				score: i % 51
				count: i % 83
			}
		}
	}
	return JsonBenchPage{
		items: items
	}
}

// jsonenc_bench_encode measures `json2.encode`, which builds and returns a new
// string on every call.
fn jsonenc_bench_encode[T](val T, iters int) JsonEncBenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		s := json2.encode[T](val)
		sink += s.len
	}
	after := gc_heap_usage().total_bytes
	return JsonEncBenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: after - before
		sink:  sink
	}
}

// jsonenc_bench_json2_append measures `json2.encode_append` into a buffer the
// caller reuses. The buffer is cleared before every call.
fn jsonenc_bench_json2_append[T](val T, iters int) JsonEncBenchRow {
	mut buf := []u8{cap: 16 * 1024}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		buf.clear()
		json2.encode_append[T](val, mut buf)
		sink += buf.len
	}
	after := gc_heap_usage().total_bytes
	return JsonEncBenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: after - before
		sink:  sink
	}
}

// jsonenc_bench_json2_append_string is the same encoder with the copy into a
// string a `Response.body` assignment needs.
fn jsonenc_bench_json2_append_string[T](val T, iters int) JsonEncBenchRow {
	mut buf := []u8{cap: 16 * 1024}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		buf.clear()
		json2.encode_append[T](val, mut buf)
		s := buf.bytestr()
		sink += s.len
	}
	after := gc_heap_usage().total_bytes
	return JsonEncBenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: after - before
		sink:  sink
	}
}

// jsonenc_bench_response_json measures `Response.json` into a reused context,
// which is the path a handler takes now.
fn jsonenc_bench_response_json[T](val T, iters int) JsonEncBenchRow {
	mut c := vix.Ctx{}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		c.reset()
		c.resp.json(val)
		sink += c.resp.body_buf.len
	}
	after := gc_heap_usage().total_bytes
	return JsonEncBenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: after - before
		sink:  sink
	}
}

// jsonenc_bench_check asserts that every path produces the same bytes for the
// fixture, so a faster row cannot be a different answer.
fn jsonenc_bench_check[T](label string, val T) {
	expected := json2.encode[T](val)
	mut buf := []u8{cap: 16 * 1024}
	json2.encode_append[T](val, mut buf)
	json2_out := buf.bytestr()
	mut c := vix.Ctx{}
	c.resp.json(val)
	response_out := c.resp.body_buf.bytestr()
	assert json2_out == expected, '${label}: encode_append differs from encode'
	assert response_out == expected, '${label}: Response.json differs from encode'
}

// JsonEncBenchNamed is a labelled encoder row.
struct JsonEncBenchNamed {
	name string
	row  JsonEncBenchRow
}

// jsonenc_bench_report prints the four rows for one fixture.
fn jsonenc_bench_report[T](label string, val T, iters int, print bool) (i64, int) {
	jsonenc_bench_check[T](label, val)
	encode := jsonenc_bench_encode[T](val, iters)
	append := jsonenc_bench_json2_append[T](val, iters)
	append_string := jsonenc_bench_json2_append_string[T](val, iters)
	response_json := jsonenc_bench_response_json[T](val, iters)
	rows := [
		JsonEncBenchNamed{'json2.encode', encode},
		JsonEncBenchNamed{'json2.encode_append', append},
		JsonEncBenchNamed{'json2.encode_append + bytestr', append_string},
		JsonEncBenchNamed{'vix.Response.json', response_json},
	]
	if print {
		for row in rows {
			println('${label:8s} ${row.name:28s}: ${f64(row.row.ns) / iters:8.1f} ns/op, ${f64(row.row.bytes) / iters:8.1f} B/op')
		}
	}
	mut sink := i64(0)
	for row in rows {
		sink += row.row.sink
	}
	return sink, encode.sink
}

fn jsonenc_bench_all(print bool) (i64, int) {
	user := jsonenc_bench_user()
	page := jsonenc_bench_page()
	u_sink, u_out := jsonenc_bench_report[JsonBenchUser]('user', user, 50_000, print)
	p_sink, p_out := jsonenc_bench_report[JsonBenchPage]('page', page, 2_000, print)
	return u_sink + p_sink, u_out + p_out
}

fn main() {
	// The first pass pays for the CPU frequency ramp; the second is the table to
	// read. Both passes verify that the encoders agree byte for byte.
	jsonenc_bench_all(false)
	sink, total_out := jsonenc_bench_all(true)
	assert sink > 0 && total_out > 0
}
