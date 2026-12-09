module middleware

import io
import json2
import os
import strings
import time
import vix
import vix.test

// Micro-benchmark for the structured sink: what one JSON line costs, and what the
// rejected shape — one `json2.encode` per field into a builder that starts empty —
// costs next to it. It is gated behind VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test middleware/logger_bench_test.v
const logger_bench_iters = 300_000

// logger_bench_entry is one representative entry: a two-parameter path, a route
// pattern, a 200 and a 26-character request id.
const logger_bench_entry = LogEntry{
	method:     'GET'
	path:       '/api/v1/users/42/posts/7'
	route:      '/api/v1/users/{id}/posts/{post}'
	status:     200
	duration:   1250
	request_id: '01J8Z9K3V7Q2M4N6P8R0S2T4V6'
}

// log_json_line_allocating is the rejected shape: every string is encoded into its
// own string and copied into a builder that grows from zero. It stays in the
// benchmark so the difference is measured rather than argued.
fn log_json_line_allocating(e &LogEntry) string {
	mut sb := strings.Builder{}
	sb.write_string('{"time":"')
	sb.write_string(time.utc().format_rfc3339())
	sb.write_string('","method":')
	sb.write_string(json2.encode(e.method))
	sb.write_string(',"path":')
	sb.write_string(json2.encode(e.path))
	sb.write_string(',"route":')
	sb.write_string(json2.encode(e.route))
	sb.write_string(',"status":')
	sb.write_decimal(i64(e.status))
	sb.write_string(',"duration_ns":')
	sb.write_decimal(i64(e.duration))
	sb.write_string(',"request_id":')
	sb.write_string(json2.encode(e.request_id))
	sb.write_byte(`}`)
	return sb.str()
}

// bench_discard is the stream the sink rows write to: it counts the bytes and keeps
// nothing, so the row measures the line and the write without the terminal.
struct BenchDiscard {
mut:
	bytes i64
}

fn (mut d BenchDiscard) write(data []u8) !int {
	d.bytes += data.len
	return data.len
}

// bench_line runs `f` twice and reports the second pass: the first pays for the CPU
// frequency ramp. `gc_heap_usage().total_bytes` is cumulative, so its delta over the
// loop is the allocated bytes per call, not the live heap.
fn bench_line(label string, f fn (e &LogEntry) string) {
	mut sink := 0
	f(&logger_bench_entry)
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	for _ in 0 .. logger_bench_iters {
		sink += f(&logger_bench_entry).len
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / logger_bench_iters
	bytes := f64(after - before) / logger_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
}

// bench_sink measures a sink end to end: the line and the write to the stream.
fn bench_sink(label string, f LogSink) {
	mut out := BenchDiscard{}
	f(&logger_bench_entry, mut out)
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	for _ in 0 .. logger_bench_iters {
		f(&logger_bench_entry, mut out)
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / logger_bench_iters
	bytes := f64(after - before) / logger_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (written ${out.bytes})')
}

// BenchState is the application struct the end-to-end rows serve from.
struct BenchState {}

// bench_end_to_end_app builds an application with one parameterised route, optionally
// behind the logger, so the rows differ in nothing but the middleware.
fn bench_end_to_end_app(mw vix.Middleware) !&vix.App {
	app := vix.new(&BenchState{})
	app.routes(fn [mw] (mut r vix.Router) ! {
		if mw != vix.Middleware(unsafe { nil }) {
			r.use(mw)
		}
		r.get('/users/{id}', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.param('id'))
		})!
	})!
	return app
}

// bench_end_to_end measures what the middleware adds to a request: the same route with
// no middleware, with the text sink and with the JSON sink, all writing to a discard
// stream, so the row measures the framework and not the terminal.
fn bench_end_to_end(label string, mw vix.Middleware) ! {
	app := bench_end_to_end_app(mw)!
	mut client := test.new(app)
	client.get('/users/42')
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	mut sink := 0
	for _ in 0 .. logger_bench_iters {
		sink += client.get('/users/42').text().len
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / logger_bench_iters
	bytes := f64(after - before) / logger_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
}

// empty_recover_middleware is the candidate shape for a logger that catches a panic:
// a frame around the handler that does nothing but install `recover`, so the row
// prices the frame alone.
fn empty_recover_middleware() vix.Middleware {
	return fn (next vix.Handler) vix.Handler {
		return fn [next] (mut c vix.Ctx) ! {
			defer {
				if _ := recover() {}
			}
			next(mut c)!
		}
	}
}

// bench_all runs every row once. The test runs it twice and the second pass is the
// one to read: the first pays for the CPU frequency ramp.
fn bench_all() {
	discard := BenchDiscard{}
	bench_end_to_end('request, no logger', vix.Middleware(unsafe { nil })) or {}
	bench_end_to_end('request, empty recover frame', empty_recover_middleware()) or {}
	bench_end_to_end('request, logger text', logger(sink: log_text, out: &discard)) or {}
	bench_end_to_end('request, logger json', logger(sink: log_json, out: &discard)) or {}
	bench_sink('log_text', log_text)
	bench_sink('log_json', log_json)
	bench_line('log_text_line', log_text_line)
	bench_line('log_json_line', log_json_line)
	bench_line('rejected per-field encode', log_json_line_allocating)
}

fn test_log_json_line_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	bench_all()
	bench_all()
}
