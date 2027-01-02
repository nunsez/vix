module ws

import net
import time
import vix
import vix.hub
import vix.http1
import vix.socket_server

// WsState is the application state of these tests. The plugin does not read it;
// the app needs a pointer so the routes have the same shape as a real one.
@[heap]
struct WsState {}

struct WsAttachFailConn {
mut:
	closed bool
}

fn (mut c WsAttachFailConn) read(mut buf []u8) !int {
	_ = buf
	return 0
}

fn (mut c WsAttachFailConn) write(data []u8) !int {
	return data.len
}

fn (mut c WsAttachFailConn) close() ! {
	c.closed = true
}

fn (mut c WsAttachFailConn) set_read_timeout(_ time.Duration) {}

fn (mut c WsAttachFailConn) set_write_timeout(_ time.Duration) {}

fn (c &WsAttachFailConn) fd() int {
	return -1
}

fn test_a_failed_hub_attach_closes_the_detached_connection() ! {
	mut loop := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		loop.close()
	}
	app := vix.new(&WsState{})
	app.routes(fn [loop] (mut r vix.Router) ! {
		r.get('/ws', new_on(loop))!
	})!
	mut conn := &WsAttachFailConn{}
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		path:    '/ws'.bytes()
		headers: 'Host: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'.bytes()
		conn:    conn
	}
	app.serve(raw)
	loop.poll_once(10 * time.millisecond)!
	assert conn.closed, 'a failed hub attach must close the detached connection'
}

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn run_server(app &vix.App, addr string, done chan string) {
	mut message := ''
	app.run(http1.new(listen: socket_server.listen_for_test(addr))) or { message = err.msg() }
	done <- message
}

fn wait_listening(addr string, done chan string) !bool {
	for _ in 0 .. 200 {
		mut message := ''
		if done.try_pop(mut message) == .success {
			// The server reports why it stopped; a refusal to start is not a busy
			// port, and saying so would hide it.
			return error('the server stopped: ${message}')
		}
		mut conn := net.dial_tcp(addr) or {
			time.sleep(10 * time.millisecond)
			continue
		}
		conn.close()!
		return true
	}
	return error('the server did not start on ${addr}')
}

fn start_ws(handler WsHandler) !(&vix.App, string, chan string) {
	return start_ws_opts(handler)
}

fn start_ws_opts(handler WsHandler, opts hub.HubOpts) !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app := vix.new(&WsState{})
		loop := app.hub(opts)!
		app.routes(fn [loop, handler] (mut r vix.Router) ! {
			r.get('/ws', new_on(loop, handler))!
		})!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// start_ws_churn is start_ws_opts with one worker and a plain route, so a request
// that follows a handshake reuses the same worker's request arena.
fn start_ws_churn(handler WsHandler) !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app := vix.new(&WsState{})
		loop := app.hub(hub.HubOpts{})!
		app.configure(workers: 1)
		app.routes(fn [loop, handler] (mut r vix.Router) ! {
			r.get('/ws', new_on(loop, handler))!
			r.get('/churn', churn_handler)!
		})!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// churn_handler allocates a block in the request arena, so the request after it
// starts from memory an earlier request used.
fn churn_handler(mut c vix.Ctx) ! {
	payload := 'x'.repeat(64 * 1024)
	c.resp.text('${payload.len}')
}

// churn asks for a large answer, which rewrites the worker's request arena.
fn churn(addr string) ! {
	mut conn := net.dial_tcp(addr)!
	defer {
		conn.close() or {}
	}
	conn.write_string('GET /churn HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')!
	read_head(mut conn)!
}

// client_frame builds a masked client frame, the shape a browser sends.
fn client_frame(opcode u8, payload []u8, fin bool) []u8 {
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	mut out := []u8{cap: payload.len + 8}
	out << (if fin { u8(0x80) } else { u8(0) }) | opcode
	if payload.len < 126 {
		out << 0x80 | u8(payload.len)
	} else {
		out << 0x80 | 126
		out << u8(payload.len >> 8)
		out << u8(payload.len & 0xff)
	}
	out << mask
	for i, byte in payload {
		out << byte ^ mask[i & 3]
	}
	return out
}

fn handshake_request(path string, key string, version string, extra string) string {
	return 'GET ${path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: ${version}\r\n${extra}\r\n'
}

// read_head reads the response head and stops at its blank line. It reads one
// byte at a time so it cannot consume bytes that follow the head: a server that
// writes a frame right after the handshake would otherwise lose it here and the
// caller would wait for a frame that was already read.
fn read_head(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 1}
	for {
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed before the response head')
		}
		acc << buf[..n]
		if acc.len >= 4 && acc[acc.len - 4..].bytestr() == '\r\n\r\n' {
			return acc.bytestr()
		}
	}
}

fn read_into(mut conn net.TcpConn, mut buf []u8) ! {
	mut off := 0
	for off < buf.len {
		mut rest := unsafe { buf[off..] }
		n := conn.read(mut rest)!
		if n <= 0 {
			return error('connection closed after ${off} of ${buf.len} bytes')
		}
		off += n
	}
}

// read_frame reads one unmasked server frame. The plugin never masks a frame it
// writes, so the mask bit is not expected here.
fn read_frame(mut conn net.TcpConn) !(u8, []u8) {
	mut head := []u8{len: 2}
	read_into(mut conn, mut head)!
	opcode := head[0] & 0x0f
	mut len := int(head[1] & 0x7f)
	if len == 126 {
		mut ext := []u8{len: 2}
		read_into(mut conn, mut ext)!
		len = (int(ext[0]) << 8) | int(ext[1])
	} else if len == 127 {
		mut ext := []u8{len: 8}
		read_into(mut conn, mut ext)!
		len = 0
		for byte in ext {
			len = len * 256 + int(byte)
		}
	}
	mut payload := []u8{len: len}
	read_into(mut conn, mut payload)!
	return opcode, payload
}

fn close_code(payload []u8) int {
	if payload.len < 2 {
		return -1
	}
	return (int(payload[0]) << 8) | int(payload[1])
}

fn echo_handler() WsHandler {
	return WsHandler{
		on_message: fn (mut ws Ws, msg WsMessage) {
			if msg.text {
				ws.write_text_bytes(msg.data) or {}
			} else {
				ws.write_binary(msg.data) or {}
			}
		}
	}
}

fn test_handshake_text_binary_fragments_ping_and_close() {
	app, addr, done := start_ws(echo_handler())!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols'), 'expected 101, got "${head}"'
	assert head.contains('Upgrade: websocket'), 'missing Upgrade, got "${head}"'
	assert head.contains('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo='), 'wrong accept, got "${head}"'

	conn.write(client_frame(op_text, 'hello'.bytes(), true))!
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'hello'.bytes()

	conn.write(client_frame(op_binary, [u8(1), 2, 3], true))!
	bop, bpayload := read_frame(mut conn)!
	assert bop == op_binary
	assert bpayload == [u8(1), 2, 3]

	// A fragmented message arrives once, with the pieces joined.
	conn.write(client_frame(op_text, 'he'.bytes(), false))!
	conn.write(client_frame(op_continuation, 'llo'.bytes(), true))!
	fop, fpayload := read_frame(mut conn)!
	assert fop == op_text
	assert fpayload == 'hello'.bytes()

	// The plugin answers a ping itself; the app never sees it.
	conn.write(client_frame(op_ping, 'p'.bytes(), true))!
	pop, ppayload := read_frame(mut conn)!
	assert pop == op_pong
	assert ppayload == 'p'.bytes()

	conn.write(client_frame(op_close, [u8(0x03), 0xe8, `b`, `y`, `e`], true))!
	cop, cpayload := read_frame(mut conn)!
	assert cop == op_close
	assert close_code(cpayload) == 1000
	conn.close()!
}

fn test_bad_key_is_400_and_bad_version_is_426() {
	app, addr, done := start_ws(echo_handler())!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'not-base64!', '13', ''))!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 400'), 'expected 400, got "${head}"'
	conn.close()!

	mut conn2 := net.dial_tcp(addr)!
	conn2.set_read_timeout(2 * time.second)
	conn2.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '12', ''))!
	head2 := read_head(mut conn2)!
	assert head2.starts_with('HTTP/1.1 426'), 'expected 426, got "${head2}"'
	assert head2.contains('Sec-WebSocket-Version: 13'), 'missing version header, got "${head2}"'
	conn2.close()!
}

fn test_a_message_over_the_limit_closes_with_1009() {
	app, addr, done := start_ws(max_message: 4)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	conn.write(client_frame(op_text, 'hello'.bytes(), true))!
	op, payload := read_frame(mut conn)!
	assert op == op_close
	assert close_code(payload) == 1009
	conn.close()!
}

fn test_subprotocol_is_selected_and_origin_is_checked() {
	app, addr, done := start_ws(
		protocols:    ['chat']
		check_origin: fn (origin string) bool {
			return origin == 'https://ok.example'
		}
	)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13',
		'Sec-WebSocket-Protocol: superchat, chat\r\nOrigin: https://ok.example\r\n'))!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101'), 'expected 101, got "${head}"'
	assert head.contains('Sec-WebSocket-Protocol: chat'), 'expected chat, got "${head}"'
	conn.close()!

	mut bad_origin := net.dial_tcp(addr)!
	bad_origin.set_read_timeout(2 * time.second)
	bad_origin.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13',
		'Sec-WebSocket-Protocol: chat\r\nOrigin: https://bad.example\r\n'))!
	origin_head := read_head(mut bad_origin)!
	assert origin_head.starts_with('HTTP/1.1 403'), 'expected 403, got "${origin_head}"'
	bad_origin.close()!

	mut no_protocol := net.dial_tcp(addr)!
	no_protocol.set_read_timeout(2 * time.second)
	no_protocol.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13',
		'Sec-WebSocket-Protocol: other\r\nOrigin: https://ok.example\r\n'))!
	protocol_head := read_head(mut no_protocol)!
	assert protocol_head.starts_with('HTTP/1.1 400'), 'expected 400, got "${protocol_head}"'
	no_protocol.close()!
}

fn test_ten_thousand_messages_are_all_answered() {
	app, addr, done := start_ws(
		on_message: fn (mut ws Ws, msg WsMessage) {
			ws.write_text(msg.data.bytestr()) or {}
		}
	)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(10 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	for i in 0 .. 10_000 {
		conn.write(client_frame(op_text, 'm${i}'.bytes(), true))!
		op, payload := read_frame(mut conn)!
		assert op == op_text
		assert payload == 'm${i}'.bytes(), 'message ${i} came back wrong'
	}
	conn.close()!
}

fn test_on_open_close_and_request_snapshot() {
	opened := chan bool{cap: 1}
	closed := chan string{cap: 1}
	handler := WsHandler{
		capture_request: true
		on_open:         fn [opened] (mut ws Ws) {
			opened <- ws.request.path == '/ws' && ws.request.query == 'token=abc'
				&& ws.request.header('X-Token') == 'xyz' && ws.request.protocol == ''
			ws.write_text('hi') or {}
		}
		on_close:        fn [closed] (mut ws Ws) {
			closed <- '${ws.close_code}:${ws.close_reason}'
		}
	}
	app, addr, done := start_ws(handler)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws?token=abc', 'dGhlIHNhbXBsZSBub25jZQ==', '13',
		'X-Token: xyz\r\n'))!
	read_head(mut conn)!
	saw_open := <-opened
	assert saw_open, 'on_open saw the wrong request snapshot'
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'hi'.bytes()
	conn.write(client_frame(op_close, [u8(0x03), 0xe8, `b`, `y`, `e`], true))!
	cop, _ := read_frame(mut conn)!
	assert cop == op_close
	// The client has seen the close frame, so it closes its side; on_close then
	// runs when the server reads that EOF instead of waiting for the close
	// timeout to expire.
	conn.close()!
	got := <-closed
	assert got == '1000:bye', 'on_close saw ${got}'
}

fn test_idle_timeout_closes_with_1001() {
	app, addr, done := start_ws(idle_timeout: 60 * time.millisecond)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	time.sleep(250 * time.millisecond)
	op, payload := read_frame(mut conn)!
	assert op == op_close
	assert close_code(payload) == 1001
	conn.close()!
}

fn test_a_control_frame_between_fragments() {
	app, addr, done := start_ws(echo_handler())!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	conn.write(client_frame(op_text, 'he'.bytes(), false))!
	conn.write(client_frame(op_ping, 'p'.bytes(), true))!
	conn.write(client_frame(op_continuation, 'llo'.bytes(), true))!
	pop, ppayload := read_frame(mut conn)!
	assert pop == op_pong
	assert ppayload == 'p'.bytes()
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'hello'.bytes()
	conn.close()!
}

fn test_a_message_split_across_reads() {
	app, addr, done := start_ws(echo_handler())!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	frame := client_frame(op_text, 'hello'.bytes(), true)
	conn.write(frame[..3])!
	time.sleep(20 * time.millisecond)
	conn.write(frame[3..])!
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'hello'.bytes()
	conn.close()!
}

fn test_a_server_initiated_close_from_on_message() {
	app, addr, done := start_ws(
		on_message: fn (mut ws Ws, msg WsMessage) {
			ws.close(4000, 'bye') or {}
		}
	)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	conn.write(client_frame(op_text, 'x'.bytes(), true))!
	op, payload := read_frame(mut conn)!
	assert op == op_close
	assert close_code(payload) == 4000
	assert payload[2..].bytestr() == 'bye'
	conn.close()!
}

fn test_a_client_disconnect_mid_frame_is_1006() {
	closed := chan int{cap: 1}
	app, addr, done := start_ws(
		on_close: fn [closed] (mut ws Ws) {
			closed <- ws.close_code
		}
	)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	// A masked text frame that declares five payload bytes and sends none.
	conn.write([u8(0x81), 0x85, 0x37, 0xfa, 0x21, 0x3d])!
	conn.close()!
	code := <-closed
	assert code == 1006
}

fn test_an_oversized_message_does_not_close_the_connection() {
	app, addr, done := start_ws_opts(WsHandler{
		on_message: fn (mut ws Ws, msg WsMessage) {
			big := []u8{len: 2000, init: `a`}
			ws.write_binary(big) or {
				ws.write_text('err') or {}
				return
			}
			ws.write_text('sent') or {}
		}
	}, max_pending_bytes: 1024)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	conn.write(client_frame(op_text, 'x'.bytes(), true))!
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'err'.bytes()
	// The connection survived the oversized write and still serves.
	conn.write(client_frame(op_text, 'y'.bytes(), true))!
	op2, payload2 := read_frame(mut conn)!
	assert op2 == op_text
	assert payload2 == 'err'.bytes()
	conn.close()!
}

fn test_shutdown_sends_1001() {
	app, addr, done := start_ws_opts(WsHandler{}, close_timeout: 100 * time.millisecond)!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	app.stop() or {}
	op, payload := read_frame(mut conn)!
	assert op == op_close
	assert close_code(payload) == 1001
	_ := <-done
	conn.close()!
}

fn test_an_invalid_close_code_is_an_error_and_keeps_the_connection() {
	errored := chan bool{cap: 1}
	app, addr, done := start_ws(
		on_message: fn [errored] (mut ws Ws, msg WsMessage) {
			ws.close(999, '') or {
				errored <- true
				ws.write_text('ok') or {}
				return
			}
		}
	)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	conn.write(client_frame(op_text, 'x'.bytes(), true))!
	got := <-errored
	assert got, 'close(999) did not return an error'
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'ok'.bytes()
	conn.close()!
}

fn test_a_close_reason_is_cut_to_the_control_frame_limit() {
	app, addr, done := start_ws(
		on_message: fn (mut ws Ws, msg WsMessage) {
			ws.close(1000, 'x'.repeat(200)) or {}
		}
	)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	read_head(mut conn)!
	conn.write(client_frame(op_text, 'x'.bytes(), true))!
	op, payload := read_frame(mut conn)!
	assert op == op_close
	assert payload.len <= 125, 'a control frame carried ${payload.len} bytes'
	assert close_code(payload) == 1000
	assert payload[2..].len <= 123, 'the reason was not cut: ${payload[2..].len} bytes'
	conn.close()!
}

// broadcast_handler subscribes the connection to `room` and then greets it. The
// greeting is written after the subscribe and both run in `on_open`, so a client
// that has read the greeting is a subscriber and the test needs no sleep.
fn broadcast_handler() WsHandler {
	return WsHandler{
		on_open: fn (mut w Ws) {
			w.client.subscribe('room') or {}
			w.write_text('ready') or {}
		}
	}
}

fn test_broadcast_frames_once_and_reaches_every_subscriber() {
	app, addr, done := start_ws(broadcast_handler())!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut first := net.dial_tcp(addr)!
	first.set_read_timeout(2 * time.second)
	first.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	_ := read_head(mut first)!
	op, payload := read_frame(mut first)!
	assert op == op_text
	assert payload == 'ready'.bytes()

	mut second := net.dial_tcp(addr)!
	second.set_read_timeout(2 * time.second)
	second.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
	_ := read_head(mut second)!
	op2, payload2 := read_frame(mut second)!
	assert op2 == op_text
	assert payload2 == 'ready'.bytes()

	broadcast(app.hub()!, 'room', 'hello room')
	bop, bpayload := read_frame(mut first)!
	assert bop == op_text
	assert bpayload == 'hello room'.bytes()
	bop2, bpayload2 := read_frame(mut second)!
	assert bop2 == op_text
	assert bpayload2 == 'hello room'.bytes()

	// A topic with no subscriber writes nothing: the next frame the clients see is
	// the next broadcast to `room`, not the one that went elsewhere.
	broadcast(app.hub()!, 'elsewhere', 'nobody')
	// An empty message is a legal text frame, and the frame is two bytes, so
	// `Hub.publish` does not drop it the way it drops an empty payload.
	broadcast(app.hub()!, 'room', '')
	eop, epayload := read_frame(mut first)!
	assert eop == op_text
	assert epayload.len == 0, 'expected an empty message, got ${epayload.len} bytes'
	eop2, epayload2 := read_frame(mut second)!
	assert eop2 == op_text
	assert epayload2.len == 0, 'expected an empty message, got ${epayload2.len} bytes'

	first.close()!
	second.close()!
}

fn test_broadcast_reaches_subscribers_on_every_pool_loop() {
	app, addr, done := start_ws_opts(broadcast_handler(), hub.HubOpts{
		workers: 4
	})!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conns := []net.TcpConn{cap: 4}
	defer {
		for mut conn in conns {
			conn.close() or {}
		}
	}
	for _ in 0 .. 4 {
		mut conn := net.dial_tcp(addr)!
		conn.set_read_timeout(2 * time.second)
		conn.write_string(handshake_request('/ws', 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
		_ := read_head(mut conn)!
		op, payload := read_frame(mut conn)!
		assert op == op_text, 'expected the ready frame, got opcode ${op}'
		assert payload == 'ready'.bytes(), 'expected ready, got "${payload.bytestr()}"'
		conns << conn
	}
	assert app.hub()!.workers() == 4, 'expected the pool to keep its worker count'
	broadcast(app.hub()!, 'room', 'across loops')
	for mut conn in conns {
		op, payload := read_frame(mut conn)!
		assert op == op_text, 'expected a text frame, got opcode ${op}'
		assert payload == 'across loops'.bytes(), 'expected the broadcast, got "${payload.bytestr()}"'
	}
}

// test_the_request_snapshot_survives_the_request_that_opened_it churns the
// worker's request memory after the handshake, then uses the connection: the
// upgrade snapshot outlives the request that opened it.
fn test_the_request_snapshot_survives_the_request_that_opened_it() {
	checked := chan bool{cap: 1}
	handler := WsHandler{
		capture_request: true
		on_message:      fn [checked] (mut ws Ws, msg WsMessage) {
			checked <- ws.request.path == '/ws' && ws.request.query == 'token=abc'
				&& ws.request.header('X-Token') == 'xyz'
			ws.write_text(msg.data.bytestr()) or {}
		}
	}
	app, addr, done := start_ws_churn(handler)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws?token=abc', 'dGhlIHNhbXBsZSBub25jZQ==', '13',
		'X-Token: xyz\r\n'))!
	read_head(mut conn)!
	for _ in 0 .. 3 {
		churn(addr)!
	}
	conn.write(client_frame(op_text, 'hello'.bytes(), true))!
	op, payload := read_frame(mut conn)!
	assert op == op_text
	assert payload == 'hello'.bytes()
	got := <-checked
	assert got, 'the request snapshot did not survive the arena'
}

fn test_the_request_snapshot_is_opt_in() {
	opened := chan bool{cap: 1}
	handler := WsHandler{
		on_open: fn [opened] (mut ws Ws) {
			opened <- ws.request.path == '' && ws.request.query == ''
				&& ws.request.headers.len == 0 && ws.request.protocol == ''
			ws.write_text('hi') or {}
		}
	}
	app, addr, done := start_ws(handler)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string(handshake_request('/ws?token=abc', 'dGhlIHNhbXBsZSBub25jZQ==', '13',
		'X-Token: xyz\r\n'))!
	read_head(mut conn)!
	saw_open := <-opened
	assert saw_open, 'the default snapshot must be empty'
	op, payload := read_frame(mut conn)!
	assert op == op_text && payload == 'hi'.bytes()
	conn.close()!
}

fn test_a_reused_ws_resets_its_snapshot_and_close_state() {
	opened := chan string{cap: 2}
	closed := chan bool{cap: 2}
	handler := WsHandler{
		capture_request: true
		on_open:         fn [opened] (mut ws Ws) {
			opened <- '${ws.request.path}:${ws.close_code}:${ws.close_reason}'
		}
		on_close:        fn [closed] (mut ws Ws) {
			closed <- ws.close_code == 1000
		}
	}
	app, addr, done := start_ws(handler)!
	defer {
		app.stop() or {}
		_ := <-done
	}
	for path in ['/ws?first=1', '/ws?second=2'] {
		mut conn := net.dial_tcp(addr)!
		conn.set_read_timeout(2 * time.second)
		conn.write_string(handshake_request(path, 'dGhlIHNhbXBsZSBub25jZQ==', '13', ''))!
		read_head(mut conn)!
		seen := <-opened
		assert seen == '${path[..3]}:0:', 'unexpected reused state: "${seen}"'
		conn.write(client_frame(op_close, [u8(0x03), 0xe8], true))!
		_, _ := read_frame(mut conn)!
		closed_ok := <-closed
		assert closed_ok, 'expected a normal close for ${path}'
		conn.close()!
	}
}

fn test_validate_ws_key_accepts_only_canonical_16_byte_keys() {
	assert validate_ws_key('dGhlIHNhbXBsZSBub25jZQ=='.bytes())
	assert !validate_ws_key('not-base64!'.bytes())
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25jZQ='.bytes())
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25jZQ==='.bytes())
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25jZR=='.bytes()), 'non-zero unused bits must be rejected'
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25jZQ==\r\n'.bytes())
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25jZQ'.bytes())
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25j=Q'.bytes())
	assert !validate_ws_key('dGhlIHNhbXBsZSBub25j_Q=='.bytes())
}

fn test_the_pending_buffer_is_reused_between_feeds() {
	mut ws := Ws{
		handler: WsHandler{
			on_message: fn (mut w Ws, msg WsMessage) {
				_ = w
				_ = msg
			}
		}
		decoder: FrameDecoder{
			max_message: 64
		}
		pending: []u8{cap: 64}
	}
	frame := client_frame(op_text, 'hello'.bytes(), true)
	ws.feed(frame)
	assert ws.pending.len == 0, 'expected the frame to be consumed, got ${ws.pending.len} bytes left'
	first := ws.pending.data
	ws.feed(frame)
	assert ws.pending.data == first, 'expected the pending buffer to be reused'
}
