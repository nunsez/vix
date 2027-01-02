module test

import io
import time

// MemoryConn is the `vix.Conn` of a handler test: the bytes a handler writes are
// recorded in `writes`, a read returns the bytes in `reads`, and `close` is
// observable. A handler that took its connection over — a WebSocket handshake, an
// SSE head, a custom protocol — is checked by comparing bytes instead of opening
// a socket.
//
// A read with nothing in `reads` is `io.Eof`, as from a peer that hung up, so a
// loop that stops on the error stops in the test too.
pub struct MemoryConn {
pub mut:
	// writes is every byte a handler wrote, in order.
	writes []u8
	// reads is the queue a handler reads: the test fills it before the request,
	// and every read consumes from its front.
	reads []u8
	// closed reports whether a handler closed the connection.
	closed bool
mut:
	read_timeout  time.Duration
	write_timeout time.Duration
}

fn (mut c MemoryConn) read(mut buf []u8) !int {
	if c.reads.len == 0 {
		return io.Eof{}
	}
	n := copy(mut buf, c.reads)
	c.reads = c.reads[n..].clone()
	return n
}

fn (mut c MemoryConn) write(data []u8) !int {
	c.writes << data
	return data.len
}

fn (mut c MemoryConn) close() ! {
	c.closed = true
}

fn (mut c MemoryConn) set_read_timeout(d time.Duration) {
	c.read_timeout = d
}

fn (mut c MemoryConn) set_write_timeout(d time.Duration) {
	c.write_timeout = d
}
