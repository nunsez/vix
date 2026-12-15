module main

import strings
import time
import vix
import vix.adapter.kit

// Benchmark of an in-memory response from the handler's body builder through the
// serializer: JSON of a small DTO and a 50-item page, a large HTML string, and
// HTML rendered into a builder the way a template does it. The context and the
// output buffer are reused as an adapter reuses them, so the row is the body
// build plus one serialization.
//
//	v -prod run benchmarks/response_body.v

struct BenchUser {
	name   string
	age    int
	email  string
	tags   []string
	active bool
}

struct BenchRating {
	score int
	count int
}

struct BenchItem {
	id       int
	name     string
	category string
	price    int
	quantity int
	active   bool
	tags     []string
	rating   BenchRating
}

struct BenchPage {
	items []BenchItem
}

struct Row {
	label string
	ns    i64
	bytes u64
	iters int
	sink  int
}

fn bench_user() BenchUser {
	return BenchUser{
		name:   'ada lovelace'
		age:    36
		email:  'ada@example.com'
		tags:   ['math', 'code', 'analytical-engine']
		active: true
	}
}

fn bench_page() BenchPage {
	mut items := []BenchItem{cap: 50}
	for i in 0 .. 50 {
		items << BenchItem{
			id:       i + 1
			name:     'Item ${i + 1}'
			category: 'cat-${i % 11}'
			price:    100 + i * 37 % 900
			quantity: i % 97
			active:   i % 3 != 0
			tags:     ['tag-${i % 7}', 'tag-${i % 13}', 'tag-${i % 5}']
			rating:   BenchRating{
				score: i % 51
				count: i % 83
			}
		}
	}
	return BenchPage{
		items: items
	}
}

fn large_html() string {
	mut sb := strings.new_builder(96 * 1024)
	sb.write_string('<!doctype html><html><body><main>')
	for i in 0 .. 1200 {
		sb.write_string('<section id="item-${i}"><h2>Item ${i}</h2><p>Some text for item ${i}.</p></section>')
	}
	sb.write_string('</main></body></html>')
	return sb.str()
}

fn json_user_row(val BenchUser, iters int) Row {
	mut c := vix.Ctx{}
	mut out := []u8{cap: 256}
	method := 'GET'.bytes()
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		c.reset()
		c.resp.json(val)
		out.clear()
		kit.write_response(mut out, &c, method)
		sink += out.len
	}
	after := gc_heap_usage().total_bytes
	return Row{'json user', sw.elapsed().nanoseconds() / iters, after - before, iters, sink}
}

fn json_page_row(val BenchPage, iters int) Row {
	mut c := vix.Ctx{}
	mut out := []u8{cap: 16 * 1024}
	method := 'GET'.bytes()
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		c.reset()
		c.resp.json(val)
		out.clear()
		kit.write_response(mut out, &c, method)
		sink += out.len
	}
	after := gc_heap_usage().total_bytes
	return Row{'json page', sw.elapsed().nanoseconds() / iters, after - before, iters, sink}
}

fn html_string_row(page string, iters int) Row {
	mut c := vix.Ctx{}
	mut out := []u8{cap: page.len + 256}
	method := 'GET'.bytes()
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		c.reset()
		c.resp.html(page)
		out.clear()
		kit.write_response(mut out, &c, method)
		sink += out.len
	}
	after := gc_heap_usage().total_bytes
	return Row{'html string', sw.elapsed().nanoseconds() / iters, after - before, iters, sink}
}

// html_builder_row builds the page into a builder and hands the string to
// `html`, which is what a template that returns a string pays today.
fn html_builder_row(page string, iters int) Row {
	mut c := vix.Ctx{}
	mut out := []u8{cap: page.len + 256}
	method := 'GET'.bytes()
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		c.reset()
		mut sb := strings.new_builder(page.len)
		sb.write_string(page)
		c.resp.html(sb.str())
		out.clear()
		kit.write_response(mut out, &c, method)
		sink += out.len
	}
	after := gc_heap_usage().total_bytes
	return Row{'html builder', sw.elapsed().nanoseconds() / iters, after - before, iters, sink}
}

// html_bytes_row renders the same page directly into the response's reusable
// byte buffer, with no builder and no intermediate string.
fn html_bytes_row(page string, iters int) Row {
	mut c := vix.Ctx{}
	mut out := []u8{cap: page.len + 256}
	method := 'GET'.bytes()
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut sink := 0
	for _ in 0 .. iters {
		c.reset()
		c.resp.html_bytes(fn [page] (mut buf []u8) ! {
			unsafe { buf.push_many(page.str, page.len) }
		}) or { panic(err) }
		out.clear()
		kit.write_response(mut out, &c, method)
		sink += out.len
	}
	after := gc_heap_usage().total_bytes
	return Row{'html bytes', sw.elapsed().nanoseconds() / iters, after - before, iters, sink}
}

fn report(row Row) {
	println('${row.label:-16s} ${row.ns:8d} ns/op  ${f64(row.bytes) / row.iters:9.1f} B/op  checksum ${row.sink}')
}

fn main() {
	user := bench_user()
	page := bench_page()
	html := large_html()
	// The first pass pays for the CPU frequency ramp; the second is the table.
	for pass in 1 .. 3 {
		println('pass ${pass}')
		report(json_user_row(user, 50_000))
		report(json_page_row(page, 2_000))
		report(html_string_row(html, 2_000))
		report(html_builder_row(html, 2_000))
		report(html_bytes_row(html, 2_000))
	}
}
