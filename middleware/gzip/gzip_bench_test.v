module gzip

import os
import time
import vix
import vix.test

// Micro-benchmark for gzip on a Text body: one 4 KiB response through the real
// middleware and in-process client. It is gated behind VIX_BENCH so that
// `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test middleware/gzip/gzip_bench_test.v
const gzip_bench_iters = 5_000

struct GzipBenchState {}

fn test_gzip_text_body_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut raw := []u8{len: 4096}
	for i in 0 .. raw.len {
		raw[i] = u8((i * 73 + 41) % 256)
	}
	body := raw.bytestr()
	mut app := vix.new(&GzipBenchState{})
	app.use(new(mut app))
	app.routes(fn [body] (mut r vix.Router) ! {
		r.get('/large', fn [body] (mut c vix.Ctx) ! {
			c.resp.text(body)
		})!
		r.get('/large-vary', fn [body] (mut c vix.Ctx) ! {
			c.resp.text(body)
			c.resp.set_header(.content_type, 'text/plain; charset=utf-8')!
			c.resp.set_header(.vary, 'Origin')!
		})!
	})!
	mut client := test.new(app)
	client.header(.accept_encoding, 'gzip').get('/large')
	client.get('/large-vary')
	for pass in 1 .. 3 {
		mut before := gc_heap_usage().total_bytes
		mut start := time.sys_mono_now()
		mut sink := 0
		for _ in 0 .. gzip_bench_iters {
			sink += client.header(.accept_encoding, 'gzip').get('/large').text().len
		}
		mut elapsed := time.sys_mono_now() - start
		mut after := gc_heap_usage().total_bytes
		per_op := f64(elapsed) / gzip_bench_iters
		bytes := f64(after - before) / gzip_bench_iters
		println('pass ${pass}: gzip text ${per_op:.0f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
		before = gc_heap_usage().total_bytes
		start = time.sys_mono_now()
		mut vary_sink := 0
		for _ in 0 .. gzip_bench_iters {
			vary_sink += client.get('/large-vary').text().len
		}
		elapsed = time.sys_mono_now() - start
		after = gc_heap_usage().total_bytes
		println('pass ${pass}: gzip vary+content-type ${f64(elapsed) / gzip_bench_iters:.0f} ns/op, ${f64(after - before) / gzip_bench_iters:.0f} B/op (sink ${vary_sink})')
	}
}

// test_gzip_levels_bench measures the same 4 KiB text body at levels 1, 6 and 9,
// so the default and the effective-score trade-off have a reproducible row.
fn test_gzip_levels_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut raw := []u8{len: 4096}
	for i in 0 .. raw.len {
		raw[i] = u8((i * 73 + 41) % 256)
	}
	body := raw.bytestr()
	iters := 2_000
	for level in [1, 6, 9] {
		mut app := vix.new(&GzipBenchState{})
		app.use(new(mut app, level: level))
		app.routes(fn [body] (mut r vix.Router) ! {
			r.get('/large', fn [body] (mut c vix.Ctx) ! {
				c.resp.text(body)
			})!
		})!
		mut client := test.new(app)
		client.header(.accept_encoding, 'gzip').get('/large')
		for pass in 1 .. 3 {
			before := gc_heap_usage().total_bytes
			start := time.sys_mono_now()
			mut sink := 0
			for _ in 0 .. iters {
				sink += client.header(.accept_encoding, 'gzip').get('/large').text().len
			}
			elapsed := time.sys_mono_now() - start
			after := gc_heap_usage().total_bytes
			if pass == 2 {
				println('level ${level}: gzip text ${f64(elapsed) / iters:.0f} ns/op, ${f64(after - before) / iters:.0f} B/op, body ${sink / iters} B')
			}
		}
	}
}
