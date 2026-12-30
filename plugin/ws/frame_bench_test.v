module ws

import encoding.utf8
import os
import time

// Micro-benchmark for the WebSocket frame fast paths. It compares the word-at-a-time
// unmask and the ASCII-first UTF-8 check with the bytewise forms they replace, on
// payloads shaped like echo traffic. Gated behind VIX_BENCH so `v test` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test plugin/ws/frame_bench_test.v
const frame_bench_iters = 500_000

fn bench_bytewise_unmask(mut payload []u8, mask []u8) {
	for i in 0 .. payload.len {
		payload[i] ^= mask[i & 3]
	}
}

fn test_ws_frame_fast_path_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	mut word_payload := 'abcdefgh'.repeat(8).bytes()
	mut byte_payload := word_payload.clone()
	for pass in 1 .. 4 {
		mut sw := time.new_stopwatch()
		for _ in 0 .. frame_bench_iters {
			unmask(mut word_payload, mask)
		}
		word_ns := sw.elapsed().nanoseconds() / frame_bench_iters
		sw = time.new_stopwatch()
		for _ in 0 .. frame_bench_iters {
			bench_bytewise_unmask(mut byte_payload, mask)
		}
		byte_ns := sw.elapsed().nanoseconds() / frame_bench_iters
		if pass == 3 {
			println('unmask 64 B: word ${word_ns} ns/op, bytewise ${byte_ns} ns/op')
		}
	}
	ascii := 'abcdefgh'.repeat(128).bytes()
	for pass in 1 .. 4 {
		mut sw := time.new_stopwatch()
		for _ in 0 .. frame_bench_iters {
			if !valid_utf8(ascii.data, ascii.len) {
				panic('valid ASCII rejected')
			}
		}
		fast_ns := sw.elapsed().nanoseconds() / frame_bench_iters
		sw = time.new_stopwatch()
		for _ in 0 .. frame_bench_iters {
			if !utf8.validate(ascii.data, ascii.len) {
				panic('valid ASCII rejected')
			}
		}
		full_ns := sw.elapsed().nanoseconds() / frame_bench_iters
		if pass == 3 {
			println('utf8 1024 B ASCII: ascii-first ${fast_ns} ns/op, utf8.validate ${full_ns} ns/op')
		}
	}
}
