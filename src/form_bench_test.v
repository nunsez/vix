module vix

import os
import time

// Micro-benchmark for the form accessor. It is gated behind VIX_BENCH so that
// `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test form_bench_test.v
const form_bench_body = 'name=ada+lovelace&email=ada%40example.com&role=admin&empty='

const form_bench_iters = 200_000

// form_bench_ctx builds a request whose body is the urlencoded fixture.
fn form_bench_ctx() &Ctx {
	return &Ctx{
		req: Request{
			raw: &RawRequest{
				method:  'POST'.bytes()
				path:    '/'.bytes()
				headers: 'Content-Type: application/x-www-form-urlencoded\r\n'.bytes()
				source:  BodySource(Buffered{
					data: form_bench_body.bytes()
				})
			}
		}
	}
}

fn test_form_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut sink := 0
	// Cached access: the form is parsed once, then every call is the state lookup
	// and the field scan a middleware plus a handler pays.
	mut cached := form_bench_ctx()
	_ := cached.req.form()!
	for _ in 0 .. 1000 {
		form := cached.req.form()!
		sink += (form.value('name') or { '' }).len
	}
	gc_collect()
	before_cached := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	for _ in 0 .. form_bench_iters {
		form := cached.req.form()!
		sink += (form.value('name') or { '' }).len
	}
	after_cached := gc_heap_usage().total_bytes
	println('form() cached: ${f64(sw.elapsed().nanoseconds()) / f64(form_bench_iters):.1f} ns/op, ${f64(after_cached - before_cached) / f64(form_bench_iters):.1f} B/op')

	// Parse every iteration: the body copy, the urlencoded scan and the field
	// slice. The context is rebuilt so the cache is cold each time.
	gc_collect()
	before_parse := gc_heap_usage().total_bytes
	sw2 := time.new_stopwatch()
	for _ in 0 .. form_bench_iters {
		mut ctx := form_bench_ctx()
		form := ctx.req.form()!
		sink += (form.value('name') or { '' }).len
	}
	after_parse := gc_heap_usage().total_bytes
	println('form() parse: ${f64(sw2.elapsed().nanoseconds()) / f64(form_bench_iters):.1f} ns/op, ${f64(after_parse - before_parse) / f64(form_bench_iters):.1f} B/op')

	// One field through the fast path: the body is copied once, but the field slice
	// and the other values are not built. The context is rebuilt so the cache is cold.
	gc_collect()
	before_value := gc_heap_usage().total_bytes
	sw3 := time.new_stopwatch()
	for _ in 0 .. form_bench_iters {
		mut ctx := form_bench_ctx()
		fv := ctx.req.form_value('name')!
		sink += (fv.value or { '' }).len
	}
	after_value := gc_heap_usage().total_bytes
	println('form_value() one field: ${f64(sw3.elapsed().nanoseconds()) / f64(form_bench_iters):.1f} ns/op, ${f64(after_value - before_value) / f64(form_bench_iters):.1f} B/op')

	// The same field after form() parsed the body: the cached form answers.
	mut warm := form_bench_ctx()
	_ := warm.req.form()!
	for _ in 0 .. 1000 {
		fv := warm.req.form_value('name')!
		sink += (fv.value or { '' }).len
	}
	gc_collect()
	before_warm := gc_heap_usage().total_bytes
	sw4 := time.new_stopwatch()
	for _ in 0 .. form_bench_iters {
		fv := warm.req.form_value('name')!
		sink += (fv.value or { '' }).len
	}
	after_warm := gc_heap_usage().total_bytes
	println('form_value() cached: ${f64(sw4.elapsed().nanoseconds()) / f64(form_bench_iters):.1f} ns/op, ${f64(after_warm - before_warm) / f64(form_bench_iters):.1f} B/op')
	if sink == 0 {
		println('sink ${sink}')
	}
}
