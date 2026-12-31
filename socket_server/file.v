module socket_server

#include "sendfile.h"

import os
import time

fn C.vix_socket_server_sendfile(out_fd int, in_fd int, offset i64, len i64) i64

// send_file_tls sends a file body through a TLS session in fixed chunks, since
// the kernel's copy primitive only speaks plaintext descriptors.
fn send_file_tls(mut t TlsConn, path string, start i64, length i64, timeout time.Duration) bool {
	mut file := os.open(path) or { return false }
	defer {
		file.close()
	}
	mut buf := []u8{len: 64 * 1024}
	mut sent := i64(0)
	for sent < length {
		left := length - sent
		want := int(if left < buf.len { left } else { buf.len })
		n := file.read_bytes_into(u64(start + sent), mut buf[..want]) or { return false }
		if n == 0 {
			return false
		}
		if !t.write_all_blocking(buf[..n], timeout) {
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
	mut file := os.open(path) or { return false }
	defer {
		file.close()
	}
	sent := C.vix_socket_server_sendfile(fd, file.fd, start, length)
	if sent == length {
		return true
	}
	if sent < 0 {
		return copy_file(fd, mut file, start, length)
	}
	return copy_file(fd, mut file, start + sent, length - sent)
}

// copy_file reads the file in fixed chunks and writes them, which is the path a
// platform without a copy primitive takes and the path that finishes a copy the
// kernel stopped.
fn copy_file(fd int, mut file os.File, start i64, length i64) bool {
	mut buf := []u8{len: 64 * 1024}
	mut sent := i64(0)
	for sent < length {
		left := length - sent
		want := int(if left < buf.len { left } else { buf.len })
		n := file.read_bytes_into(u64(start + sent), mut buf[..want]) or { return false }
		if n == 0 {
			return false
		}
		if !write_all(fd, buf[..n]) {
			return false
		}
		sent += n
	}
	return true
}
