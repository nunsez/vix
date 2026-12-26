module vix

import sync.stdatomic
import time

// DetachedConn is one connection a handler took away from the adapter and left to
// outlive its request. The application keeps the entry until the handler returns,
// so a shutdown can close the connection and wait for the handler, and `closed`
// records which of the two closed it first.
struct DetachedConn {
mut:
	conn   Conn
	closed bool
}

// track_detached registers a connection that outlives the handler which took it,
// so `stop` can close it and wait for that handler, and returns the registration
// id `release_detached` takes. The id, not the connection, is the identity of a
// registration: an interface compares its value, so two value-shaped connections
// with the same fields would be the same connection.
//
// It fails once a shutdown has started, because that shutdown has already
// counted the handlers it waits for and would not wait for this one. Nothing is
// registered and nothing is closed on that error, so the caller still owns the
// connection. The registration happens before the handler runs, so a shutdown
// that starts at any point after this call sees the connection and cannot return
// before the handler does.
pub fn (mut a App) track_detached(conn Conn) !u64 {
	a.detached_mu.lock()
	defer {
		a.detached_mu.unlock()
	}
	if stdatomic.load_u64(&a.stopping) != 0 {
		return vix_error('detached connection refused: the application is shutting down')
	}
	a.next_detached++
	id := a.next_detached
	a.detached_conns[id] = DetachedConn{
		conn: conn
	}
	return id
}

// release_detached unregisters the connection `track_detached` returned `id` for
// and closes it, unless a shutdown already closed it. It is the last thing a
// detached handler does, so the application knows the handler has returned and
// the connection has one closer.
//
// The entry stays registered until the close returns: `detached` is the count a
// shutdown waits for, and a count that dropped before the descriptor was released
// would let the caller reuse it while this thread still owned it.
pub fn (mut a App) release_detached(id u64) {
	a.detached_mu.lock()
	entry := a.detached_conns[id] or {
		a.detached_mu.unlock()
		return
	}
	if entry.closed {
		// The shutdown already closed it; the handler has returned now, so the
		// adapter-owned handle can be released.
		a.detached_conns.delete(id)
		a.detached_mu.unlock()
		release_conn(entry.conn)
		return
	}
	a.detached_conns[id] = DetachedConn{
		conn:   entry.conn
		closed: true
	}
	a.detached_mu.unlock()
	mut c := entry.conn
	c.close() or { eprintln('${err_prefix}detached connection: ${err.msg()}') }
	release_conn(entry.conn)
	a.detached_mu.lock()
	a.detached_conns.delete(id)
	a.detached_mu.unlock()
}

// detached returns how many detached handlers are still running. A shutdown waits
// for this count to reach zero, and a handler that is registered but has not
// started yet is already counted.
pub fn (a &App) detached() int {
	a.detached_mu.lock()
	n := a.detached_conns.len
	a.detached_mu.unlock()
	return n
}

// close_detached closes every tracked connection that is still open, so a handler
// blocked in a read returns. The entries stay in the registry until the handler
// releases them, which is what lets `stop` wait for the handler and not just for
// the socket. A second shutdown finds every entry already closed and closes
// nothing twice.
fn (mut a App) close_detached() {
	a.detached_mu.lock()
	mut conns := []Conn{cap: a.detached_conns.len}
	for id, entry in a.detached_conns {
		if entry.closed {
			continue
		}
		a.detached_conns[id] = DetachedConn{
			conn:   entry.conn
			closed: true
		}
		conns << entry.conn
	}
	a.detached_mu.unlock()
	for conn in conns {
		mut c := conn
		c.close() or { eprintln('${err_prefix}shutdown: ${err.msg()}') }
	}
}

// await_detached waits until every detached handler has returned, bounded by the
// deadline. A handler still running at the deadline is reported, not waited for:
// the process is about to exit either way, and an unbounded wait would hang it.
fn (a &App) await_detached(deadline u64) ! {
	for {
		left := a.detached()
		if left == 0 {
			return
		}
		if time.sys_mono_now() >= deadline {
			return vix_error('shutdown timed out with ${left} detached handler(s) still running')
		}
		time.sleep(drain_poll_interval)
	}
}
