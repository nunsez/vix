module main

// The `json` profile's document work, measured without a socket: reads a
// directory of `.raw` requests (HttpArena's corpus), runs every body through the
// same parse, reorder and encode the route uses, and prints the throughput of
// each phase. Without a directory argument it measures a built-in sample body
// instead, so `v make.vsh bench` can run it without the corpus.
//
// It exists because the profile's number on the board is a mix of this and the
// transport, and a change to the parser needs a number of its own. Best of
// several rounds, so a scheduling hiccup does not decide the result.
import os
import strconv
import strings
import time
import vix.jsondoc

// bench_rounds is how many times each phase runs; the fastest round is reported.
const bench_rounds = 15

// default_repeats repeats the built-in sample so one round lasts long enough to
// time without clock resolution deciding the result.
const default_repeats = 4096

// default_body is a small JSON document with nested objects, arrays and mixed
// scalar values, used when no corpus directory is given.
const default_body = '[{"id":1,"name":"Alpha Widget","category":"electronics","price":328,"quantity":15,"active":true,"tags":["sale","heavy-duty","popular"],"rating":{"score":48,"count":53}},{"id":2,"name":"Pro Valve","category":"tools","price":347,"quantity":95,"active":false,"tags":["fast","new"],"rating":{"score":15,"count":259}}]'

fn main() {
	bodies, total := bench_bodies(os.args) or {
		eprintln(err.msg())
		exit(1)
	}
	if bodies.len == 0 {
		eprintln('no JSON bodies to measure')
		exit(1)
	}
	println('${bodies.len} bodies, ${total / bodies.len} bytes average')
	for _ in 0 .. 3 {
		bench_parse_fresh(bodies)
		bench_parse_reused(bodies)
		bench_full_fresh(bodies)
		bench_full_reused(bodies)
	}
	parse_fresh := best_of(bodies, bench_parse_fresh)
	parse_reused := best_of(bodies, bench_parse_reused)
	full_fresh := best_of(bodies, bench_full_fresh)
	full_reused := best_of(bodies, bench_full_reused)
	println('parse fresh          ${bench_mbps(total, parse_fresh):7.1f} MB/s  ${alloc_parse_fresh(bodies):8.1f} B/op')
	println('parse reused         ${bench_mbps(total, parse_reused):7.1f} MB/s  ${alloc_parse_reused(bodies):8.1f} B/op')
	println('parse+encode fresh   ${bench_mbps(total, full_fresh):7.1f} MB/s  ${alloc_full_fresh(bodies):8.1f} B/op')
	println('parse+encode reused  ${bench_mbps(total, full_reused):7.1f} MB/s  ${alloc_full_reused(bodies):8.1f} B/op')
}

fn bench_bodies(args []string) !([][]u8, int) {
	if args.len > 1 {
		return bench_corpus(args[1])!
	}
	body := default_body.bytes()
	mut bodies := [][]u8{cap: default_repeats}
	for _ in 0 .. default_repeats {
		bodies << body
	}
	return bodies, body.len * bodies.len
}

// reorder reverses every array at every depth and rotates it right by `k` mod its
// length, which is each side of the cut reversed in place.
fn reorder(mut v jsondoc.Value, k i64) {
	match v.kind() {
		.array {
			n := v.len()
			for i in 0 .. n {
				mut item := v.at(i)
				reorder(mut item, k)
			}
			if n > 1 {
				mut r := int(k % i64(n))
				if r < 0 {
					r += n
				}
				reverse(mut v, 0, r)
				reverse(mut v, r, n)
			}
		}
		.object {
			n := v.len()
			for i in 0 .. n {
				mut item := v.value(i)
				reorder(mut item, k)
			}
		}
		else {}
	}
}

// reverse reverses items `from .. to` of the array `v`.
fn reverse(mut v jsondoc.Value, from int, to int) {
	mut i := from
	mut j := to - 1
	for i < j {
		v.swap(i, j)
		i++
		j--
	}
}

// bench_corpus reads the bodies out of a directory of `.raw` requests, filling the
// `{RAND:lo:hi}` placeholders the load generator fills, so the corpus parses the
// way a real request does.
fn bench_corpus(dir string) !([][]u8, int) {
	mut bodies := [][]u8{}
	mut total := 0
	for n in 0 .. 4096 {
		data := os.read_file(os.join_path(dir, '${n:04d}.raw')) or { break }
		start := bench_body_start(data)
		if start < 0 {
			continue
		}
		body := bench_fill(data[start..].bytes())
		bodies << body
		total += body.len
	}
	return bodies, total
}

fn bench_body_start(data string) int {
	for k in 0 .. data.len - 3 {
		if data[k] == `\r` && data[k + 1] == `\n` && data[k + 2] == `\r` && data[k + 3] == `\n` {
			return k + 4
		}
	}
	return -1
}

fn bench_fill(src []u8) []u8 {
	mut sb := strings.new_builder(src.len)
	mut i := 0
	for i < src.len {
		if i + 6 < src.len && src[i] == `{` && src[i + 1..i + 6].bytestr() == 'RAND:' {
			mut end := i + 6
			for end < src.len && src[end] != `}` {
				end++
			}
			parts := src[i + 6..end].bytestr().split(':')
			if parts.len == 2 {
				lo := strconv.parse_int(parts[0], 10, 64) or { 0 }
				hi := strconv.parse_int(parts[1], 10, 64) or { 0 }
				sb.write_string(((lo + hi) / 2).str())
				i = end + 1
				continue
			}
		}
		sb.write_u8(src[i])
		i++
	}
	return sb
}

fn bench_mbps(total int, ns i64) f64 {
	if ns <= 0 {
		return 0
	}
	return f64(total) / (1024 * 1024) / (f64(ns) / 1e9)
}

fn best_of(bodies [][]u8, f fn ([][]u8) i64) i64 {
	mut best := i64(1) << 62
	for _ in 0 .. bench_rounds {
		ns := f(bodies)
		if ns < best {
			best = ns
		}
	}
	return best
}

// bench_parse_fresh measures a one-shot parse per body, the old path that
// allocates every document buffer.
fn bench_parse_fresh(bodies [][]u8) i64 {
	start := time.sys_mono_now()
	mut sink := 0
	for body in bodies {
		doc := jsondoc.parse(body) or { continue }
		sink += doc.root().len()
	}
	return bench_elapsed(start, sink)
}

// bench_parse_reused measures the route's parse path: one reusable document
// parses every body, so the buffers are grown once and no body allocates.
fn bench_parse_reused(bodies [][]u8) i64 {
	start := time.sys_mono_now()
	mut sink := 0
	mut doc := jsondoc.Doc{}
	for body in bodies {
		doc.parse(body) or { continue }
		sink += doc.root().len()
	}
	return bench_elapsed(start, sink)
}

// bench_full_fresh measures a one-shot parse and a new encoded string per body.
fn bench_full_fresh(bodies [][]u8) i64 {
	start := time.sys_mono_now()
	mut sink := 0
	for body in bodies {
		mut doc := jsondoc.parse(body) or { continue }
		mut root := doc.root()
		reorder(mut root, 7)
		sink += doc.encode().len
	}
	return bench_elapsed(start, sink)
}

// bench_full_reused measures the route's parse, reorder and encode path into a
// reusable output buffer, so both the document and the encoded bytes are written
// in place.
fn bench_full_reused(bodies [][]u8) i64 {
	start := time.sys_mono_now()
	mut sink := 0
	mut doc := jsondoc.Doc{}
	mut out := []u8{cap: 4096}
	for body in bodies {
		doc.parse(body) or { continue }
		mut root := doc.root()
		reorder(mut root, 7)
		out.clear()
		doc.encode_append(mut out)
		sink += out.len
	}
	return bench_elapsed(start, sink)
}

// alloc_parse_fresh measures the allocation of one fresh parse per body.
fn alloc_parse_fresh(bodies [][]u8) f64 {
	bench_parse_fresh(bodies)
	gc_collect()
	before := gc_heap_usage().total_bytes
	bench_parse_fresh(bodies)
	after := gc_heap_usage().total_bytes
	return f64(after - before) / bodies.len
}

// alloc_parse_reused measures the route's parse path with one document whose
// buffers survive the whole pass.
fn alloc_parse_reused(bodies [][]u8) f64 {
	mut doc := jsondoc.Doc{}
	for body in bodies {
		doc.parse(body) or { continue }
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	mut sink := 0
	for body in bodies {
		doc.parse(body) or { continue }
		sink += doc.root().len()
	}
	after := gc_heap_usage().total_bytes
	if sink == 0 {
		return 0
	}
	return f64(after - before) / bodies.len
}

// alloc_full_fresh measures the allocation of a fresh parse and a new encoded
// string per body.
fn alloc_full_fresh(bodies [][]u8) f64 {
	bench_full_fresh(bodies)
	gc_collect()
	before := gc_heap_usage().total_bytes
	bench_full_fresh(bodies)
	after := gc_heap_usage().total_bytes
	return f64(after - before) / bodies.len
}

// alloc_full_reused measures the route's parse, reorder and encode path with one
// document and one output buffer surviving the whole pass.
fn alloc_full_reused(bodies [][]u8) f64 {
	mut doc := jsondoc.Doc{}
	mut out := []u8{cap: 4096}
	for body in bodies {
		doc.parse(body) or { continue }
		mut root := doc.root()
		reorder(mut root, 7)
		out.clear()
		doc.encode_append(mut out)
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	mut sink := 0
	for body in bodies {
		doc.parse(body) or { continue }
		mut root := doc.root()
		reorder(mut root, 7)
		out.clear()
		doc.encode_append(mut out)
		sink += out.len
	}
	after := gc_heap_usage().total_bytes
	if sink == 0 {
		return 0
	}
	return f64(after - before) / bodies.len
}

// bench_elapsed keeps the loop from being optimised away and guards against a
// zero clock reading, which would read as an infinite rate.
fn bench_elapsed(start i64, sink int) i64 {
	if sink == 0 {
		return 1
	}
	return time.sys_mono_now() - start
}
