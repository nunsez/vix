module viper

import net
import os
import sync
import time

// Benchmark for the file body: a 4 MiB file goes to a socket pair whose other end a
// thread drains, so the writer is never blocked by a full socket buffer and the
// number is the copy and not the waiting. It is the evidence for the transport
// copying a file itself instead of asking the kernel to (E181). Gated behind
// VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test viper/file_bench_test.v
const file_bench_size = 4 << 20
const file_bench_rounds = 20

fn test_file_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	path := '/tmp/viper_file_bench.bin'
	os.write_file_array(path, []u8{len: file_bench_size, init: `x`}) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	mut writer := net.dial_tcp('127.0.0.1:${port}')!
	mut reader := listener.accept()!
	listener.close() or {}
	mut started := &sync.WaitGroup{}
	started.add(1)
	mut drain := []u8{len: 256 << 10}
	spawn fn [mut reader, mut drain, started] () {
		mut left := i64(file_bench_size) * file_bench_rounds
		started.done()
		for left > 0 {
			n := reader.read(mut drain) or { return }
			if n == 0 {
				return
			}
			left -= n
		}
	}()
	started.wait()
	// One warm-up round keeps the first-touch cost out of the measurement.
	send_file(writer.sock.handle, path, 0, file_bench_size)
	start := time.now()
	for _ in 0 .. file_bench_rounds {
		send_file(writer.sock.handle, path, 0, file_bench_size)
	}
	elapsed := time.since(start)
	per_copy := i64(elapsed) / file_bench_rounds
	mib := f64(file_bench_size) / f64(1 << 20)
	throughput := mib / (f64(per_copy) / f64(time.second))
	println('send_file  ${per_copy / 1000:6} us  ${throughput:8.1f} MiB/s')
	writer.close() or {}
	reader.close() or {}
}
