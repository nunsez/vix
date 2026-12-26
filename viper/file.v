module viper

#include "sendfile.h"

import hub
import net
import os
import time
import vix
import vix.adapter.kit
import vix.internal.http as ihttp

fn C.viper_sendfile(out_fd int, in_fd int, offset i64, len i64) i64

// file answers a `File` body. A plain `200` that carries a satisfiable single
// `Range` is answered as a `206` with the requested bytes; an unsatisfiable range
// is a `416`; a malformed or multi-range header is ignored and the whole file is
// served. Nothing is buffered: the head goes out first and the bytes follow from
// the file, so a large asset costs a fixed buffer and not its own size.
//
// It reports whether the connection is still usable. A file the handler promised
// but the transport cannot read is a `500` and ends the connection, because the
// response the handler built cannot be delivered.
//
// The request scope is left before anything is appended to the connection buffer,
// which outlives the request, and the path is copied out of the scope first: the
// file is opened and sent after the handler returned, while the head still reads
// the header block the handler built in that scope.
fn (mut w Worker) file(mut h hub.Hub, mut c LoopConn, arena voidptr) bool {
	kit.arena_leave(arena)
	path := c.scratch.stable_path(arena, match c.ctx.resp.body {
		vix.File { c.ctx.resp.body.path }
		else { '' }
	})
	info := os.stat(path) or {
		eprintln('vix/viper: cannot serve "${path}": ${err.msg()}')
		w.error(mut h, mut c, vix.fail(
			status:  500
			code:    'file_unreadable'
			message: 'the file cannot be read'
		))
		return false
	}
	size := info.size
	resolved := kit.resolve_content_type(c.ctx.resp.headers, c.ctx.resp.content_type_or(c.ctx.resp.content_type),
		vix.mime_for(path))
	mut start := i64(0)
	mut length := size
	mut head := kit.Head{
		status:       c.ctx.resp.status
		headers:      c.ctx.resp.headers
		content_type: resolved
		extra:        '${vix.HeaderName.accept_ranges.str()}: bytes\r\n'
		date:         w.date.cached()
		length:       size
	}
	// A range applies to a plain 200 only: a status the handler chose, and a 204 or
	// a 304, keep their own framing.
	if c.ctx.resp.status == 200 && !kit.bodyless(c.ctx.resp.status) && if_range_holds(&c.ctx, &c.st.raw) {
		rng := ihttp.parse_range(vix.request_header(c.st.raw.headers, vix.HeaderName.range.str()), size)
		match rng.kind {
			.partial {
				start = rng.start
				length = rng.length
				head = kit.Head{
					status:       206
					headers:      c.ctx.resp.headers
					content_type: resolved
					extra:        '${vix.HeaderName.content_range.str()}: bytes ${rng.start}-${rng.start + rng.length - 1}/${size}\r\n'
					length:       rng.length
				}
			}
			.unsatisfiable {
				length = 0
				head = kit.Head{
					status:  416
					headers: c.ctx.resp.headers
					extra:   '${vix.HeaderName.content_range.str()}: bytes */${size}\r\n'
				}
			}
			.none {}
		}
	}
	mut head_bytes := []u8{cap: 512}
	kit.write_head(mut head_bytes, head)
	// A HEAD and a bodyless status end at the empty line, so the connection stays
	// with the loop and not one byte of the file is read.
	if kit.bodyless(c.ctx.resp.status) || kit.is_head(c.st.raw.method) || length == 0 {
		c.out << head_bytes
		return true
	}
	if !isnil(c.tls) {
		timeout := net.tcp_default_write_timeout
		if !c.tls.write_all_blocking(c.out[c.sent..], timeout)
			|| !c.tls.write_all_blocking(head_bytes, timeout) {
			w.take(mut h, mut c, true)
			return false
		}
		c.out.clear()
		c.sent = 0
		if !send_file_tls(mut c.tls, path, start, length, timeout) {
			w.take(mut h, mut c, true)
			return false
		}
		return true
	}
	// The body is written from this thread, so the descriptor goes back to blocking
	// while it is sent: the loop cannot turn until the file is out, and the
	// alternative — queueing the file in the loop — would hold it in memory.
	net.set_blocking(c.fd, true) or {}
	mut ok := write_all(c.fd, c.out[c.sent..]) && write_all(c.fd, head_bytes)
	c.out.clear()
	c.sent = 0
	if ok {
		ok = send_file(c.fd, path, start, length)
	}
	net.set_blocking(c.fd, false) or {}
	if !ok {
		w.take(mut h, mut c, true)
		return false
	}
	return true
}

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
	sent := C.viper_sendfile(fd, file.fd, start, length)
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

// if_range_holds reports whether a request's `Range` may be honoured. An `If-Range`
// header makes the range conditional on the validator the client holds: when it
// does not name the current representation, the whole file is sent instead. A date
// is compared with the `Last-Modified` the handler wrote and an entity tag with its
// `ETag`, both as the handler spelled them, which is the comparison a client made
// when it stored the validator. An entity tag is compared strongly, so a weak tag
// never holds and the client gets the whole representation rather than a slice of a
// file it cannot prove it already has.
fn if_range_holds(c &vix.Ctx, raw &vix.RawRequest) bool {
	guard := vix.request_header(raw.headers, vix.HeaderName.if_range.str())
	if guard == '' {
		return true
	}
	etag := vix.header_value(c.resp.headers, vix.HeaderName.etag.str())
	modified := vix.header_value(c.resp.headers, vix.HeaderName.last_modified.str())
	return ihttp.if_range_holds(guard, etag, modified)
}
