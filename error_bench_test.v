module vix

import os
import time

// Micro-benchmark for the `Accept` negotiation on the error path. It is gated
// behind VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod test error_bench_test.v
const bench_browser = 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8'
const bench_api = 'application/json'
const bench_any = '*/*'

// accepts_media is the rejected design: the caller asks for one media type at a
// time, so the header is split once per question.
fn accepts_media(accept string, media string) bool {
	if accept == '' {
		return false
	}
	for part in accept.split(',') {
		range := part.all_before(';').trim_space()
		if range == media {
			return true
		}
	}
	return false
}

// error_format_split is that design wired up: three questions, three splits.
fn error_format_split(accept string) ErrorFormat {
	if accepts_media(accept, 'text/html') {
		return .html
	}
	if accepts_media(accept, 'application/json')
		|| accepts_media(accept, 'application/problem+json') {
		return .problem
	}
	return .text
}

// bench_ns returns the cost of one negotiation. The checksum keeps the loop
// from being optimised away.
fn bench_ns(accept string, f fn (string) ErrorFormat) i64 {
	n := 1_000_000
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. n {
		sink += int(f(accept)) + 1
	}
	assert sink > 0
	return sw.elapsed().nanoseconds() / n
}

fn test_error_bench() {
	for accept in [bench_browser, bench_api, bench_any] {
		assert error_format(accept) == error_format_split(accept), '${accept}: formats disagree'
	}
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	for accept in [bench_browser, bench_api, bench_any] {
		old := bench_ns(accept, error_format_split)
		new := bench_ns(accept, error_format)
		println('${accept.len:3d}B: split=${old} ns/op contains=${new} ns/op')
	}
}
