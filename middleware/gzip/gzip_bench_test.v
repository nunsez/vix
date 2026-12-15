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
	app := vix.new(&GzipBenchState{})
	app.use(new())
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
		for _ in 0 .. gzip_bench_iters {
			sink += client.header(.accept_encoding, 'gzip').get('/large').text().len
		}
		elapsed := time.sys_mono_now() - start
		after := gc_heap_usage().total_bytes
		per_op := f64(elapsed) / gzip_bench_iters
		bytes := f64(after - before) / gzip_bench_iters
		println('pass ${pass}: gzip text ${per_op:.0f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
	}
}
