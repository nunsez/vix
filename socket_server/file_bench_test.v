module socket_server

import net
import os
import sync
import time

// Benchmark for the file body: the kernel copy primitive against the chunked read
// and write. A 4 MiB file goes to a socket pair whose other end a thread drains with
// raw `recv`, so neither the write path nor the reader adds a poll per call and the
// number is the copy itself. It is the evidence for the transport asking the kernel
// to copy where the platform can (E181). Gated behind VIX_BENCH so that `v test .`
// stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test socket_server/file_bench_test.v
const file_bench_size = 4 << 20
const file_bench_rounds = 20

fn test_file_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	path := '/tmp/vix_file_bench.bin'
	os.write_file_array(path, []u8{len: file_bench_size, init: `x`}) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	bench_copy('sendfile', path, true)!
	bench_copy('read+write', path, false)!
}

// bench_copy times `rounds` copies of the file into a socket pair whose other end is
// drained by its own thread, so neither side waits for the other.
fn bench_copy(label string, path string, native bool) ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	mut writer := net.dial_tcp('127.0.0.1:${port}')!
	mut reader := listener.accept()!
	listener.close() or {}
	mut started := &sync.WaitGroup{}
	started.add(1)
	mut drain := []u8{len: 256 << 10}
	drain_fd := reader.sock.handle
	spawn fn [mut drain, started, drain_fd] () {
		mut left := i64(file_bench_size) * (file_bench_rounds + 1)
		started.done()
		for left > 0 {
			n := int(C.recv(drain_fd, drain.data, uint(drain.len), 0))
			if n <= 0 {
				return
			}
			left -= n
		}
	}()
	started.wait()
	fd := writer.sock.handle
	// One warm-up round keeps the first-touch cost out of the measurement.
	run_copy(fd, path, native)
	start := time.now()
	for _ in 0 .. file_bench_rounds {
		run_copy(fd, path, native)
	}
	elapsed := time.since(start)
	per_copy := i64(elapsed) / file_bench_rounds
	mib := f64(file_bench_size) / f64(1 << 20)
	throughput := mib / (f64(per_copy) / f64(time.second))
	println('${label:-10} ${per_copy / 1000:6} us  ${throughput:8.1f} MiB/s')
	writer.close() or {}
	reader.close() or {}
}

// run_copy sends the file once through the path `native` selects.
fn run_copy(fd int, path string, native bool) {
	if native {
		send_file(fd, path, 0, file_bench_size)
		return
	}
	mut file := os.open(path) or { return }
	defer {
		file.close()
	}
	copy_file(fd, mut file, 0, file_bench_size)
}
