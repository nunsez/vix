module http1

import io
import net
import time
import vix
import vix.socket_server
import vix.plugin.ws

// The socket test of the hub seam: a handler detaches its connection and the
// plugin attaches it to the application's loop. `http1` serves on its own loops,
// so the only thing that can break here is the connection a handler hands over —
// the loop needs its descriptor, and a connection without one cannot be watched.

// WsState is the application state of this test. The plugin does not read it; the
// application needs a pointer so its routes have the shape of a real one.
@[heap]
struct WsState {}

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn serve_ws(mut app vix.App, addr string, done chan string) {
	mut message := ''
	app.run(new(listen: socket_server.listen_for_test(addr))) or { message = err.msg() }
	done <- message
}

fn wait_listening(addr string, done chan string) !bool {
	for _ in 0 .. 200 {
		mut message := ''
		if done.try_pop(mut message) == .success {
			return false
		}
		mut conn := net.dial_tcp(addr) or {
			time.sleep(10 * time.millisecond)
			continue
		}
		conn.close() or {}
		return true
	}
	return error('the server did not start on ${addr}')
}

// start binds an application with a WebSocket route to a free port and waits until
// it answers. A port taken between `free_addr` and the bind makes `run` return an
// error; that attempt is retried with a fresh app.
fn start_ws() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		mut app := vix.new(&WsState{})
		_ := app.hub(workers: 1)!
		app.routes(fn (mut r vix.Router) ! {
			r.get('/ping', fn (mut c vix.Ctx) ! {
				c.resp.text('ok')
			})!
			r.get('/ws', ws.new(
				on_message: fn (mut w ws.Ws, msg ws.WsMessage) {
					w.write_text_bytes(msg.data) or {}
				}
			))!
		})!
		addr := free_addr()!
		mut done := chan string{}
		spawn serve_ws(mut app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// read_head reads one response head, the empty line included.
fn read_head(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 1024}
	for {
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed before the head was complete')
		}
		acc << buf[..n]
		text := acc.bytestr()
		if text.contains('\r\n\r\n') {
			return text
		}
	}
}

// read_text_frame reads one text frame and returns its payload. The server does
// not mask, and the test sends a message short enough for the one-byte length.
fn read_text_frame(mut conn net.TcpConn) !string {
	mut head := []u8{len: 2}
	io.read_full(mut conn, mut head)!
	if head[0] != 0x81 {
		return error('expected a text frame, got the first byte ${head[0]}')
	}
	if (head[1] & 0x80) != 0 || head[1] > 125 {
		return error('expected a short unmasked frame, got the length byte ${head[1]}')
	}
	mut payload := []u8{len: head[1]}
	io.read_full(mut conn, mut payload)!
	return payload.bytestr()
}

// masked_text frames `text` the way a client must: one masked text frame, with
// the mask of RFC 6455 applied to every byte.
fn masked_text(text string) []u8 {
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	bytes := text.bytes()
	mut frame := []u8{cap: bytes.len + 6}
	frame << u8(0x81)
	frame << u8(0x80 | u8(bytes.len))
	frame << mask
	for i, b in bytes {
		frame << b ^ mask[i % 4]
	}
	return frame
}

fn test_a_detached_connection_reaches_the_hub() {
	app, addr, done := start_ws()!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /ws HTTP/1.1\r\nHost: ${addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols\r\n'), head
	conn.write(masked_text('hello'))!
	reply := read_text_frame(mut conn)!
	conn.close() or {}
	assert reply == 'hello', 'expected the hub to echo the message, got "${reply}"'
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// A detached connection is attached to the loop its request ran on, so the
// transport's registration ids and the hub's client ids share one map. Two
// kept-alive requests on the single loop give the worker an id the hub would
// hand to its first client if the two counters were independent.
fn test_a_hub_client_id_does_not_collide_with_a_worker_connection() {
	app, addr, done := start_ws()!
	mut keep := []&net.TcpConn{}
	for _ in 0 .. 2 {
		mut c := net.dial_tcp(addr)!
		c.set_read_timeout(2 * time.second)
		c.write_string('GET /ping HTTP/1.1\r\nHost: ${addr}\r\nConnection: keep-alive\r\n\r\n')!
		head := read_head(mut c)!
		assert head.starts_with('HTTP/1.1 200 OK\r\n'), head
		keep << c
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /ws HTTP/1.1\r\nHost: ${addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols\r\n'), head
	conn.write(masked_text('hello'))!
	reply := read_text_frame(mut conn)!
	conn.close() or {}
	assert reply == 'hello', 'expected the hub to echo the message, got "${reply}"'
	for mut c in keep {
		c.close() or {}
	}
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}
