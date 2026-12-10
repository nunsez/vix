module vix

import io
import os
import strings
import time

// Micro-benchmark for the event encoder: what one event costs when the buffer is
// reused, and what the rejected shape — the split-and-replace encoder every
// `net.http.SSEEvent` caller writes — costs next to it. It is gated behind
// VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test sse_bench_test.v
const sse_bench_iters = 300_000

// sse_bench_event is one representative event: a UUIDv7 id, a named event and a
// 36-byte JSON payload.
const sse_bench_event = SSEEvent{
	id:    '01J8Z9K3V7Q2M4N6P8R0S2T4V6'
	event: 'tick'
	data:  '{"users":42,"posts":7,"uptime":123456}'
}

// sse_bench_multiline is the same event with a four-line payload, which is the row
// that exercises the line scan.
const sse_bench_multiline = SSEEvent{
	id:    '01J8Z9K3V7Q2M4N6P8R0S2T4V6'
	event: 'tick'
	data:  '{"users":42}\n{"posts":7}\n{"uptime":123456}\n{"ok":true}'
}

// sse_encode_splitting is the rejected shape, kept so the difference is measured
// rather than argued: every line break is normalized by `replace` and the payload
// is split into an array of strings, so a multi-line event allocates once per line.
fn sse_encode_splitting(e SSEEvent) string {
	mut sb := strings.new_builder(128)
	if e.id != '' {
		sb.write_string('id: ')
		sb.write_string(e.id.replace('\r', '').replace('\n', ''))
		sb.write_string('\n')
	}
	if e.event != '' {
		sb.write_string('event: ')
		sb.write_string(e.event.replace('\r', '').replace('\n', ''))
		sb.write_string('\n')
	}
	if e.data != '' {
		for line in e.data.replace('\r\n', '\n').replace('\r', '\n').split('\n') {
			sb.write_string('data: ')
			sb.write_string(line)
			sb.write_string('\n')
		}
	}
	if retry := e.retry {
		sb.write_string('retry: ')
		sb.write_string(retry.str())
		sb.write_string('\n')
	}
	sb.write_string('\n')
	return sb.str()
}

// SseBenchDiscard is the writer the `send` row writes to: it counts the bytes and
// keeps nothing, so the row measures the encoder and the call, not a stream.
struct SseBenchDiscard {
mut:
	bytes i64
}

fn (mut d SseBenchDiscard) write(data []u8) !int {
	d.bytes += data.len
	return data.len
}

// bench_sse_encode_into prices the writer path: one buffer, cleared and refilled
// per event, which is what `SSESender.send` does.
fn bench_sse_encode_into(label string, e &SSEEvent) {
	mut sb := strings.new_builder(256)
	e.encode_into(mut sb) or {}
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	mut sink := 0
	for _ in 0 .. sse_bench_iters {
		sb.clear()
		e.encode_into(mut sb) or {}
		sink += sb.len
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / sse_bench_iters
	bytes := f64(after - before) / sse_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
}

// bench_sse_send prices the public writer end to end: the event and the write.
fn bench_sse_send(label string, e &SSEEvent) {
	mut discard := SseBenchDiscard{}
	mut w := io.Writer(&discard)
	mut events := sse_sender(mut w)
	events.send(e) or {}
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	for _ in 0 .. sse_bench_iters {
		events.send(e) or {}
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / sse_bench_iters
	bytes := f64(after - before) / sse_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (written ${discard.bytes})')
}

// bench_sse_comment prices the keep-alive line, which is the cheapest thing a
// stream can write.
fn bench_sse_comment(label string) {
	mut discard := SseBenchDiscard{}
	mut w := io.Writer(&discard)
	mut events := sse_sender(mut w)
	events.comment('ping') or {}
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	for _ in 0 .. sse_bench_iters {
		events.comment('ping') or {}
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / sse_bench_iters
	bytes := f64(after - before) / sse_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (written ${discard.bytes})')
}

// bench_sse_encode prices the convenience form, which returns a string per event.
fn bench_sse_encode(label string, e &SSEEvent) {
	e.encode() or {}
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	mut sink := 0
	for _ in 0 .. sse_bench_iters {
		sink += e.encode() or { '' }.len
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / sse_bench_iters
	bytes := f64(after - before) / sse_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
}

// bench_sse_splitting prices the rejected encoder with the same payloads.
fn bench_sse_splitting(label string, e &SSEEvent) {
	sse_encode_splitting(e)
	before := gc_heap_usage().total_bytes
	start := time.sys_mono_now()
	mut sink := 0
	for _ in 0 .. sse_bench_iters {
		sink += sse_encode_splitting(e).len
	}
	elapsed := time.sys_mono_now() - start
	after := gc_heap_usage().total_bytes
	per_op := f64(elapsed) / sse_bench_iters
	bytes := f64(after - before) / sse_bench_iters
	println('${label}: ${per_op:.1f} ns/op, ${bytes:.0f} B/op (sink ${sink})')
}

// bench_sse_all runs every row once. The test runs it twice and the second pass is
// the one to read: the first pays for the CPU frequency ramp.
fn bench_sse_all() {
	bench_sse_encode_into('encode_into, reused buffer (one line)', &sse_bench_event)
	bench_sse_encode_into('encode_into, reused buffer (four lines)', &sse_bench_multiline)
	bench_sse_send('SSESender.send, discard writer (one line)', &sse_bench_event)
	bench_sse_send('SSESender.send, discard writer (four lines)', &sse_bench_multiline)
	bench_sse_comment('SSESender.comment, discard writer')
	bench_sse_encode('encode, convenience form (one line)', &sse_bench_event)
	bench_sse_splitting('rejected split encoder (one line)', &sse_bench_event)
	bench_sse_splitting('rejected split encoder (four lines)', &sse_bench_multiline)
}

fn test_sse_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	bench_sse_all()
	bench_sse_all()
}
