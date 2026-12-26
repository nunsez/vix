module vix

import time

// Conn is a connection a handler took away from the adapter. The core names the
// contract and never imports `net`, so an adapter hands over its own connection
// and a test can hand over two buffers instead of a socket: `&net.TcpConn`
// satisfies the interface, and an adapter may return a wrapper that adds the
// `close` semantics below.
//
// A handler that takes a connection writes the status line, the headers and the
// blank line itself, so the adapter sends nothing of the response the chain
// built.
pub interface Conn {
mut:
	// read reads at most `buf.len` bytes into `buf` and returns how many it read.
	// A peer that closed the connection is an `io.Eof` error, as with
	// `io.Reader`, so a loop stops on the error and never on a zero count.
	read(mut buf []u8) !int
	// write writes every byte of `data` or returns an error.
	write(data []u8) !int
	// close closes the connection. It is safe to call from another thread and it
	// unblocks a `read` waiting on this connection, which is what lets a shutdown
	// stop a handler that detached it.
	close() !
	// set_read_timeout bounds a read; a zero duration means no timeout.
	set_read_timeout(d time.Duration)
	// set_write_timeout bounds a write; a zero duration means no timeout.
	set_write_timeout(d time.Duration)
}

// ConnReleaser is the optional adapter cleanup for a connection object that owns
// a heap handle outside the socket. The core calls it after the connection is
// closed and its last owner has returned, so a detached connection is released
// exactly once. `&net.TcpConn` does not implement it; a transport that allocates
// its own view does.
pub interface ConnReleaser {
mut:
	release()
}

// release_conn hands an adapter-owned connection handle back after close.
fn release_conn(conn Conn) {
	mut c := conn
	if mut c is ConnReleaser {
		c.release()
	}
}

// Takeover records what a handler did with the connection of its request. The
// mark is a field of `Response` and not of `Ctx`, so it fits the padding the
// response already had: the takeover mark adds no bytes to the context or the response.
// It is set at most once per request; a second claim is an error.
pub enum Takeover {
	none
	takeover
	detach
}

// conn_is_nil reports whether a `Conn` holds no connection. An interface value
// cannot be compared with `isnil` or `none`; comparing it with a nil `Conn` is
// the form V accepts, and it checks the type word, so a `Conn` that holds a nil
// pointer is not "no connection".
fn conn_is_nil(c Conn) bool {
	return c == Conn(unsafe { nil })
}

// takeover_mode returns what the handler did with the connection of this
// response, which is what an adapter reads before it writes anything. `none`
// means the adapter owns the response; `takeover` and `detach` mean the handler
// wrote the bytes itself and the adapter writes nothing. The mark is private, so
// it can only be set by `Ctx.takeover` and `Ctx.detach`, the two calls that also
// hand the connection over.
pub fn (c &Response) takeover_mode() Takeover {
	return c.takeover
}

// serving_loop returns the opaque event loop of the transport that served the
// request, or nil when the adapter has none or the request came from the
// in-process client. It is the loop a detached connection can stay on.
pub fn (c &Ctx) serving_loop() voidptr {
	if isnil(c.req.raw) {
		return unsafe { nil }
	}
	return c.req.raw.loop
}

// conn returns the connection of this request without taking it, or `none` when
// the request has none: the in-process test client and an adapter without a
// hijack path build no connection. A handler reads the raw bytes through it and
// leaves the response to the adapter; `takeover` and `detach` take it.
pub fn (c &Ctx) conn() ?Conn {
	if isnil(c.req.raw) || conn_is_nil(c.req.raw.conn) {
		return none
	}
	return c.req.raw.conn
}

// takeover takes the connection away from the adapter and returns it. The
// adapter writes no response for this request and closes the connection when the
// handler returns, so the handler writes the status line, the headers and the
// blank line itself and owns the bytes on the wire from then on:
//
//	mut conn := c.takeover()!
//	conn.write('HTTP/1.1 101 Switching Protocols\r\n\r\n'.bytes())!
//
// `on_status` is skipped for a takeover, because the chain produced no response
// for a hook to rewrite. A request with no connection is an error, not a nil
// dereference, and so is a second claim: the connection has one owner per
// request. Use `detach` for a connection that must outlive the handler.
pub fn (mut c Ctx) takeover() !Conn {
	return c.claim(.takeover)
}

// detach takes the connection away from the adapter and marks it as outliving
// the handler: the adapter writes nothing and closes nothing, so whoever the
// handler hands the connection to owns it. The adapter frees the request arena
// when the handler returns, so from this call on the handler allocates on the
// ordinary heap and what it builds survives the request: the connection object, a
// decoder, a closure queued on the loop. A value built before the detach is still
// the arena's. A request with no connection and a second claim are errors, as with
// `takeover`.
pub fn (mut c Ctx) detach() !Conn {
	return c.claim(.detach)
}

// claim marks the response as taken and hands the connection over. It is the one
// implementation of the rule that a connection has one owner per request: a
// second claim is an error, not an overwrite, because a `detach` that a later
// `takeover` turned into a close would let the adapter close a connection the
// handler already handed to another thread.
fn (mut c Ctx) claim(mode Takeover) !Conn {
	if c.resp.takeover != .none {
		return vix_error('${mode.str()}() called after ${c.resp.takeover.str()}(): the connection is already taken')
	}
	conn := c.conn() or {
		return vix_error('${mode.str()}() needs a connection and this request has none')
	}
	c.resp.takeover = mode
	if mode == .detach {
		c.heap = heap_scope()
	}
	return conn
}
