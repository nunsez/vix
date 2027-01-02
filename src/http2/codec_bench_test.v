module http2

import os
import time

// Micro-benchmarks for the HTTP/2 codec: frame header decoding and HPACK
// decoding/encoding of a representative request and response header set. They
// are gated behind VIX_BENCH so `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test http2/codec_bench_test.v
const codec_bench_iters = 500_000

fn bench_header_block() []u8 {
	mut enc := new_hpack_encoder()
	mut block := []u8{}
	headers := [
		HeaderField{ name: ':method', value: 'GET' },
		HeaderField{ name: ':scheme', value: 'https' },
		HeaderField{ name: ':path', value: '/api/v1/users/42?page=2' },
		HeaderField{ name: ':authority', value: 'example.com' },
		HeaderField{ name: 'accept', value: 'application/json' },
		HeaderField{ name: 'user-agent', value: 'vix-bench/1.0' },
		HeaderField{ name: 'cookie', value: 'session=abc123; theme=dark' },
	]!
	enc.encode(headers, mut block) or { panic(err.msg()) }
	return block
}

fn bench_response_block() []u8 {
	mut enc := new_hpack_encoder()
	mut block := []u8{}
	headers := [
		HeaderField{ name: ':status', value: '200' },
		HeaderField{ name: 'content-type', value: 'application/json; charset=utf-8' },
		HeaderField{ name: 'content-length', value: '42' },
		HeaderField{ name: 'server', value: 'vix' },
	]!
	enc.encode(headers, mut block) or { panic(err.msg()) }
	return block
}

fn test_codec_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut frame := []u8{}
	append_frame_header(mut frame, 42, frame_data, flag_end_stream, 1) or { panic(err.msg()) }
	for pass in 1 .. 5 {
		mut sink := u64(0)
		sw := time.new_stopwatch()
		for _ in 0 .. codec_bench_iters {
			h := decode_frame_header(frame, default_max_frame_size) or { panic(err.msg()) }
			sink += u64(h.length + int(h.stream_id))
		}
		println('frame header pass ${pass}: ${sw.elapsed().nanoseconds() / codec_bench_iters:3d} ns/op (checksum ${sink})')
	}

	req := bench_header_block()
	mut dec := new_hpack_decoder()
	mut fields := []HeaderField{cap: 16}
	for pass in 1 .. 5 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. codec_bench_iters {
			dec.decode(req, mut fields, 64 << 10) or { panic(err.msg()) }
			sink += fields.len + fields[2].value.len
		}
		println('hpack decode request pass ${pass}: ${sw.elapsed().nanoseconds() / codec_bench_iters:3d} ns/op (${fields.len} fields, checksum ${sink})')
	}

	resp := bench_response_block()
	mut enc := new_hpack_encoder()
	mut block := []u8{cap: 512}
	for pass in 1 .. 5 {
		mut sink := 0
		sw := time.new_stopwatch()
		for _ in 0 .. codec_bench_iters {
			block.clear()
			enc.encode([
				HeaderField{ name: ':status', value: '200' },
				HeaderField{ name: 'content-type', value: 'application/json; charset=utf-8' },
				HeaderField{ name: 'content-length', value: '42' },
				HeaderField{ name: 'server', value: 'vix' },
			]!, mut block) or { panic(err.msg()) }
			sink += block.len
		}
		println('hpack encode response pass ${pass}: ${sw.elapsed().nanoseconds() / codec_bench_iters:3d} ns/op (${block.len} B, checksum ${sink})')
	}
}
