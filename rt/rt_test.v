module rt

import io
import net
import sync.stdatomic
import time
import vix

// RtState is the user struct of these tests: the runtime needs an application to
// register a connection with, and the handlers hold no state of their own.
@[heap]
struct RtState {}

// pair is a connected TCP pair: `server` is the side a detached handler owns and
// `client` is the peer the test drives. A real socket is what proves the `close`
// contract of `vix.Conn` — a read blocked on one thread returns when another
// closes the connection.
struct Pair {
mut:
	listener &net.TcpListener
	server   &net.TcpConn
	client   &net.TcpConn
}

fn pair() !Pair {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut client := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	return Pair{
		listener: listener
		server:   server
		client:   client
	}
}

fn (mut p Pair) close() {
	p.client.close() or {}
	p.server.close() or {}
	p.listener.close() or {}
}

// FakeConn is a `vix.Conn` that reads nothing and records its closes, so a test
// can watch the shutdown and the release without a socket. `on_close` runs inside
// `close`, before the counter: a test uses it to report the close or to hold it.
struct FakeConn {
mut:
	closes        u64
	releases      u64
	read_timeout  time.Duration
	write_timeout time.Duration
	on_close      fn () = unsafe { nil }
}

fn (mut c FakeConn) read(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	return io.Eof{}
}

fn (mut c FakeConn) write(data []u8) !int {
	return data.len
}

fn (mut c FakeConn) close() ! {
	if !isnil(c.on_close) {
		c.on_close()
	}
	stdatomic.add_u64(&c.closes, 1)
}

fn (mut c FakeConn) set_read_timeout(d time.Duration) {
	c.read_timeout = d
}

fn (mut c FakeConn) set_write_timeout(d time.Duration) {
	c.write_timeout = d
}

fn (mut c FakeConn) release() {
	stdatomic.add_u64(&c.releases, 1)
}

// wait_for polls `condition` until it holds or the deadline passes, so a test
// never asserts on a goroutine that has not run yet.
fn wait_for(condition fn () bool, timeout time.Duration) bool {
	deadline := time.sys_mono_now() + u64(timeout)
	for time.sys_mono_now() < deadline {
		if condition() {
			return true
		}
		time.sleep(1 * time.millisecond)
	}
	return condition()
}

// test_a_shutdown_stops_a_handler_blocked_in_a_read proves the `close` contract of
// `Conn`: the handler is waiting on the socket, and `App.stop` closes it from
// another thread and waits for the handler to return, inside `shutdown_timeout`.
fn test_a_shutdown_stops_a_handler_blocked_in_a_read() ! {
	app := vix.new(&RtState{})
	app.configure(shutdown_timeout: 500 * time.millisecond)
	mut p := pair()!
	defer {
		p.close()
	}
	entered := chan bool{cap: 1}
	serve(app, p.server, fn [entered] (mut conn vix.Conn) ! {
		entered <- true
		mut buf := []u8{len: 64}
		for {
			n := conn.read(mut buf) or { return }
			if n == 0 {
				return
			}
		}
	})!
	started := <-entered
	assert started, 'the handler must reach the read'
	assert app.detached() == 1, 'a running detached handler must be counted'
	start := time.sys_mono_now()
	app.stop()!
	elapsed := time.sys_mono_now() - start
	assert app.detached() == 0, 'the handler must release its connection before stop returns'
	assert elapsed < u64(time.second), 'the shutdown must not wait for the timeout, took ${elapsed} ns'
}

// test_a_panic_in_a_detached_handler_is_contained proves the recover frame: the
// process survives, the connection is released and closed, and the peer sees the
// close.
fn test_a_panic_in_a_detached_handler_is_contained() ! {
	app := vix.new(&RtState{})
	mut p := pair()!
	defer {
		p.close()
	}
	serve(app, p.server, fn (mut conn vix.Conn) ! {
		panic('boom')
	})!
	released := wait_for(fn [app] () bool {
		return app.detached() == 0
	}, time.second)
	assert released, 'a panicking handler must still release its connection'
	mut buf := []u8{len: 16}
	n := p.client.read(mut buf) or { 0 }
	assert n == 0, 'the runtime must close the connection, read ${n} bytes'
	app.stop()!
}

// test_a_release_keeps_counting_until_the_connection_is_closed proves that the
// registry entry outlives the descriptor: a release that unregistered the handler
// before closing would let the caller reuse the descriptor while the thread still
// owned it, and a late close would hit whatever socket took the number.
fn test_a_release_keeps_counting_until_the_connection_is_closed() ! {
	app := vix.new(&RtState{})
	entered := chan bool{cap: 1}
	release := chan bool{cap: 1}
	conn := &FakeConn{
		on_close: fn [entered, release] () {
			entered <- true
			_ := <-release
		}
	}
	returned := chan bool{cap: 1}
	serve(app, conn, fn [returned] (mut conn vix.Conn) ! {
		returned <- true
	})!
	done := <-returned
	assert done, 'the handler must run'
	started := <-entered
	assert started, 'the release must close the connection'
	assert app.detached() == 1, 'the handler is counted until its connection is closed'
	release <- true
	released := wait_for(fn [app] () bool {
		return app.detached() == 0
	}, time.second)
	assert released, 'the release must unregister the connection after the close'
	assert stdatomic.load_u64(&conn.closes) == 1, 'the connection must be closed once'
	app.stop()!
}

// test_the_runtime_closes_the_connection_when_the_handler_returns proves the
// normal path: the handler writes, returns, and the runtime closes the socket, so
// the peer reads the bytes and then an end of stream.
fn test_the_runtime_closes_the_connection_when_the_handler_returns() ! {
	app := vix.new(&RtState{})
	mut p := pair()!
	defer {
		p.close()
	}
	serve(app, p.server, fn (mut conn vix.Conn) ! {
		conn.write('hello'.bytes())!
	})!
	mut buf := []u8{len: 16}
	mut n := p.client.read(mut buf)!
	assert buf[..n].bytestr() == 'hello', 'expected the handler bytes, got "${buf[..n].bytestr()}"'
	n = p.client.read(mut buf) or { 0 }
	assert n == 0, 'the runtime must close the connection, read ${n} bytes'
	app.stop()!
}

// test_a_connection_handed_over_after_a_shutdown_is_refused proves the shutdown
// boundary: `serve` fails, the handler never runs, and the connection is still the
// caller's — it stays open until the caller closes it.
fn test_a_connection_handed_over_after_a_shutdown_is_refused() ! {
	app := vix.new(&RtState{})
	app.stop()!
	mut p := pair()!
	defer {
		p.close()
	}
	mut refused := false
	serve(app, p.server, fn (mut conn vix.Conn) ! {
		panic('the handler must not run after a shutdown')
	}) or { refused = true }
	assert refused, 'serve must fail once the shutdown started'
	assert app.detached() == 0, 'a refused connection must not be tracked'
	p.client.set_read_timeout(50 * time.millisecond)
	mut buf := []u8{len: 16}
	mut n := p.client.read(mut buf) or { -1 }
	assert n != 0, 'the refused connection must still be open for the caller, read ${n} bytes'
	p.server.close()!
	n = p.client.read(mut buf) or { 0 }
	assert n == 0, 'the caller must close the refused connection, read ${n} bytes'
}

// test_a_shutdown_and_a_release_close_the_connection_once proves the connection
// has one closer: the shutdown closes it and the handler's release does not close
// it again.
fn test_a_shutdown_and_a_release_close_the_connection_once() ! {
	app := vix.new(&RtState{})
	app.configure(shutdown_timeout: time.second)
	conn := &FakeConn{}
	release := chan bool{}
	serve(app, conn, fn [release] (mut conn vix.Conn) ! {
		<-release
	})!
	assert app.detached() == 1, 'the handler must be registered before it starts'
	stopped := chan bool{cap: 1}
	spawn fn [app, stopped] () {
		app.stop() or { eprintln('stop: ${err.msg()}') }
		stopped <- true
	}()
	closed := wait_for(fn [conn] () bool {
		return stdatomic.load_u64(&conn.closes) == 1
	}, time.second)
	assert closed, 'the shutdown must close the tracked connection'
	release <- true
	done := <-stopped
	assert done, 'the shutdown must return once the handler releases'
	assert stdatomic.load_u64(&conn.closes) == 1, 'the release must not close the connection a second time'
	assert stdatomic.load_u64(&conn.releases) == 1, 'the adapter handle must be released once'
	assert app.detached() == 0, 'the handler must be released'
}

// test_a_normal_release_hands_the_adapter_handle_back proves a detached handler
// that returns without a shutdown still releases the adapter-owned connection
// object once, after the close.
fn test_a_normal_release_hands_the_adapter_handle_back() ! {
	app := vix.new(&RtState{})
	conn := &FakeConn{}
	release := chan bool{}
	serve(app, conn, fn [release] (mut conn vix.Conn) ! {
		<-release
	})!
	release <- true
	released := wait_for(fn [app] () bool {
		return app.detached() == 0
	}, time.second)
	assert released, 'the handler must release its connection'
	assert stdatomic.load_u64(&conn.closes) == 1, 'release_detached must close the connection'
	assert stdatomic.load_u64(&conn.releases) == 1, 'release_detached must release the adapter handle once'
}

// test_a_handler_that_outlives_the_timeout_is_reported proves the other side of
// the bound: a handler that ignores the close is reported by `stop` after the
// timeout instead of hanging the shutdown, and it is still counted.
fn test_a_handler_that_outlives_the_timeout_is_reported() ! {
	app := vix.new(&RtState{})
	app.configure(shutdown_timeout: 50 * time.millisecond)
	conn := &FakeConn{}
	release := chan bool{}
	serve(app, conn, fn [release] (mut conn vix.Conn) ! {
		<-release
	})!
	assert app.detached() == 1, 'the handler must be registered before it starts'
	start := time.sys_mono_now()
	mut reported := false
	app.stop() or { reported = err.msg().contains('detached handler') }
	elapsed := time.sys_mono_now() - start
	assert reported, 'stop must report the handler that outlived the deadline'
	assert elapsed >= u64(40 * time.millisecond), 'stop must wait for the timeout, took ${elapsed} ns'
	assert elapsed < u64(time.second), 'stop must not wait past the timeout, took ${elapsed} ns'
	assert app.detached() == 1, 'the handler that outlived the deadline must still be counted'
	release <- true
	released := wait_for(fn [app] () bool {
		return app.detached() == 0
	}, time.second)
	assert released, 'the handler must release its connection when it returns'
	assert stdatomic.load_u64(&conn.closes) == 1, 'the shutdown must close the connection once'
}
