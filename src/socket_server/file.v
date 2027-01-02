module socket_server

#include "sendfile.h"

import os
import time

fn C.vix_socket_server_sendfile(out_fd int, in_fd int, offset i64, len i64) i64

const file_chunk_size = 64 * 1024

// send_file_tls sends a file body through a TLS session in fixed chunks, since
// the kernel's copy primitive only speaks plaintext descriptors. `buf` is the
// lane's reusable chunk buffer; the file is positioned once and then read
// sequentially, so a slice costs no per-chunk seek.
fn send_file_tls(mut t TlsConn, path string, start i64, length i64, timeout time.Duration, mut buf []u8) bool {
	if buf.len == 0 {
		return false
	}
	mut file := os.open(path) or { return false }
	defer {
		file.close()
	}
	if length == 0 {
		return true
	}
	file.seek(start, .start) or { return false }
	mut sent := i64(0)
	for sent < length {
		left := length - sent
		want := int(if left < buf.len { left } else { buf.len })
		mut chunk := unsafe { buf[..want] }
		n := file.read(mut chunk) or { return false }
		if n == 0 {
			return false
		}
		if !t.write_all_blocking(chunk[..n], timeout) {
			return false
		}
		sent += n
	}
	return true
}

// send_file writes `length` bytes of `path` starting at `start` to a descriptor.
// The kernel copies the bytes where the platform has a primitive for it, so the
// file never passes through user space; a platform without one, and a socket that
// takes a part and then stops, fall back to the chunked loop for the rest. A file
// response therefore costs a fixed 64 KiB buffer at most, whatever its size.
fn send_file(fd int, path string, start i64, length i64) bool {
	mut pool := BytePool{}
	return send_file_pooled(fd, path, start, length, mut pool)
}

// send_file_pooled is `send_file` with the fallback chunk buffer borrowed from
// `pool`, so a transport can serve repeated partial sends without allocating a
// 64 KiB buffer per response. The pool is touched only when the kernel primitive
// is missing or stops before the requested length.
fn send_file_pooled(fd int, path string, start i64, length i64, mut pool BytePool) bool {
	mut file := os.open(path) or { return false }
	defer {
		file.close()
	}
	sent := C.vix_socket_server_sendfile(fd, file.fd, start, length)
	if sent == length {
		return true
	}
	mut buf := pool.acquire(file_chunk_size, file_chunk_size)
	defer {
		pool.release(mut buf, file_chunk_size)
	}
	if sent < 0 {
		return copy_file(fd, mut file, start, length, mut buf)
	}
	return copy_file(fd, mut file, start + sent, length - sent, mut buf)
}

// copy_file reads the file in fixed chunks into `buf` and writes them, which is
// the path a platform without a copy primitive takes and the path that finishes
// a copy the kernel stopped.
fn copy_file(fd int, mut file os.File, start i64, length i64, mut buf []u8) bool {
	if length == 0 {
		return true
	}
	file.seek(start, .start) or { return false }
	mut sent := i64(0)
	for sent < length {
		left := length - sent
		want := int(if left < i64(buf.len) { left } else { i64(buf.len) })
		mut chunk := unsafe { buf[..want] }
		n := file.read(mut chunk) or { return false }
		if n == 0 {
			return false
		}
		if !write_all(fd, chunk[..n]) {
			return false
		}
		sent += n
	}
	return true
}
