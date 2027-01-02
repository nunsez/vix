module vix

import io
import os
import strings
import time

// Micro-benchmark for the multipart parser. It is gated behind VIX_BENCH so that
// `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test multipart_bench_test.v
const mp_bench_boundary = 'vixBenchBoundary'

// mp_bench_body is a two-part form whose upload is 64 KiB, which is the size a
// real upload spends its time in.
fn mp_bench_body() []u8 {
	mut sb := strings.new_builder(64 * 1024 + 256)
	sb.write_string('--${mp_bench_boundary}\r\n')
	sb.write_string('Content-Disposition: form-data; name="title"\r\n\r\n')
	sb.write_string('hello\r\n')
	sb.write_string('--${mp_bench_boundary}\r\n')
	sb.write_string('Content-Disposition: form-data; name="file"; filename="a.bin"\r\n')
	sb.write_string('Content-Type: application/octet-stream\r\n\r\n')
	sb.write_string('A'.repeat(64 * 1024))
	sb.write_string('\r\n--${mp_bench_boundary}--\r\n')
	return sb.str().bytes()
}

// MpBenchReader is a streaming transport that hands the body over in `size`-byte
// pieces.
struct MpBenchReader {
mut:
	data []u8
	pos  int
	size int
}

fn (mut r MpBenchReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	end := if r.pos + r.size < r.data.len { r.pos + r.size } else { r.data.len }
	n := copy(mut buf, r.data[r.pos..end])
	r.pos += n
	return n
}

// MpBenchApp is the heap state `new` needs; the multipart rows do not use it.
@[heap]
struct MpBenchApp {}

fn mp_bench_report(name string, ns i64, n int, bytes u64) {
	println('${name}: ${f64(ns) / f64(n):.1f} ns/op, ${f64(bytes) / f64(n):.1f} B/op')
}

fn test_multipart_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	payload := mp_bench_body()
	// One request for the parser rows, so their allocation is the parser's and not
	// the fixture's.
	bench_raw := &RawRequest{}
	n := 20_000
	mut sink := 0
	// One warm pass over the same bytes, so the first row does not pay the page
	// faults of the payload and read as slower than the row that calls it.
	for _ in 0 .. 100 {
		parts := parse_multipart_buffered(payload, mp_bench_boundary, bench_raw) or { continue }
		sink += parts.len
	}

	mut raw := &RawRequest{
		method:  'POST'.bytes()
		path:    '/upload'.bytes()
		headers: 'Content-Type: multipart/form-data; boundary=${mp_bench_boundary}\r\n'.bytes()
		source:  Buffered{
			data: payload
		}
	}
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw_buffered := time.new_stopwatch()
	for _ in 0 .. n {
		raw.body_taken = false
		mut c := Ctx{
			req: Request{
				raw: raw
			}
		}
		form := c.req.multipart() or { continue }
		sink += form.parts.len + form.parts[1].data.len
	}
	after := gc_heap_usage().total_bytes
	mp_bench_report('Request.multipart buffered 64 KiB', sw_buffered.elapsed().nanoseconds(), n,
		u64(after - before))

	gc_collect()
	before_parse := gc_heap_usage().total_bytes
	sw_parse := time.new_stopwatch()
	for _ in 0 .. n {
		parts := parse_multipart_buffered(payload, mp_bench_boundary, bench_raw) or { continue }
		sink += parts.len + parts[1].data.len
	}
	after_parse := gc_heap_usage().total_bytes
	mp_bench_report('parse_multipart, 64 KiB part', sw_parse.elapsed().nanoseconds(), n,
		u64(after_parse - before_parse))

	mut reader := MpBenchReader{
		data: payload
		size: 4 * 1024
	}
	raw.source = Streaming{
		reader: &reader
		length: payload.len
	}
	gc_collect()
	before_streamed := gc_heap_usage().total_bytes
	sw_streamed := time.new_stopwatch()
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
		form := c.req.multipart() or { continue }
		sink += form.parts.len + form.parts[1].data.len
	}
	after_streamed := gc_heap_usage().total_bytes
	mp_bench_report('Request.multipart streamed 64 KiB, 4 KiB pieces',
		sw_streamed.elapsed().nanoseconds(), n, u64(after_streamed - before_streamed))

	// A file part over the threshold is written to disk, which is what keeps a
	// large upload out of memory; the row prices the write, not the parse.
	dir := os.join_path(os.temp_dir(), 'vix_multipart_bench_${os.getpid()}')
	os.mkdir_all(dir)!
	defer {
		os.rmdir_all(dir) or {}
	}
	app := new(&MpBenchApp{})
	app.configure(
		multipart: MultipartOpts{
			memory_threshold: 4 * 1024
			temp_dir:         dir
		}
	)
	mut spill_reader := MpBenchReader{
		data: payload
		size: 4 * 1024
	}
	raw.source = Streaming{
		reader: &spill_reader
		length: payload.len
	}
	spill_n := 2_000
	gc_collect()
	before_spill := gc_heap_usage().total_bytes
	sw_spill := time.new_stopwatch()
	for _ in 0 .. spill_n {
		raw.body_taken = false
		raw.body_complete = false
		raw.body_read = 0
		spill_reader.pos = 0
		mut c := Ctx{
			req: Request{
				raw:     raw
				app_ptr: app
			}
		}
		form := c.req.multipart() or { continue }
		sink += form.parts.len + form.parts[1].size
		c.req.cleanup_temp()
	}
	after_spill := gc_heap_usage().total_bytes
	mp_bench_report('Request.multipart streamed 64 KiB, spill past 4 KiB',
		sw_spill.elapsed().nanoseconds(), spill_n, u64(after_spill - before_spill))

	assert sink > 0
}
