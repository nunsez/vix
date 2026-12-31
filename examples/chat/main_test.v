module main

import crypto.sha1
import encoding.base64
import json2
import net
import time
import vix
import vix.http1
import vix.socket_server

// The protocol runs on the hub and the hub owns a descriptor, so the test speaks
// to a real socket: the in-process client cannot attach a connection. The client
// half of WebSocket is here and not in the example, because a test is the only
// consumer it has.

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn run_server(app &vix.App, addr string, done chan string) {
	host, port := net.split_address(addr) or {
		done <- err.msg()
		return
	}
	mut message := ''
	app.run(http1.new(listen: [socket_server.tcp(host, int(port))])) or { message = err.msg() }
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
		conn.close()!
		return true
	}
	return error('the server did not start on ${addr}')
}

// start_chat serves the example's own routes on a free port.
fn start_chat() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app := build()!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// Peer is the test-side WebSocket client: the handshake, masked frames out and
// unmasked frames in. A read that goes past what the test asked for keeps the
// rest, so a server that writes two frames in one segment cannot lose the second.
struct Peer {
mut:
	conn  net.TcpConn
	carry []u8
}

// key is 16 bytes, the length `Sec-WebSocket-Key` has to decode to.
const key = 'vix-chat-test-01'

// ws_guid is the RFC 6455 constant the accept key is derived from.
const ws_guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

// dial opens `path`, sends the handshake and consumes the response head.
fn dial(addr string, path string) !Peer {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	mut peer := Peer{
		conn: conn
	}
	encoded := base64.encode(key.bytes())
	peer.conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${encoded}\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	head := peer.read_head()!
	assert head.starts_with('HTTP/1.1 101'), head
	// The accept value proves the server understood the handshake, so the test does
	// not accept any 101 that happens to arrive.
	accept := base64.encode(sha1.sum((encoded + ws_guid).bytes()))
	assert head.contains('Sec-WebSocket-Accept: ${accept}'), 'expected accept ${accept}, got "${head}"'
	return peer
}

// read_head reads until the blank line that ends a response head.
fn (mut p Peer) read_head() !string {
	for {
		idx := p.carry.bytestr().index('\r\n\r\n') or { -1 }
		if idx >= 0 {
			head := p.carry[..idx].bytestr()
			p.carry = p.carry[idx + 4..].clone()
			return head
		}
		p.fill()!
	}
}

// fill reads one more chunk into the carry buffer.
fn (mut p Peer) fill() ! {
	mut buf := []u8{len: 4096}
	got := p.conn.read(mut buf)!
	if got <= 0 {
		return error('the connection closed')
	}
	p.carry << buf[..got]
}

// read_exact returns the next `n` bytes, reading more when the carry is short.
fn (mut p Peer) read_exact(n int) ![]u8 {
	for p.carry.len < n {
		p.fill()!
	}
	out := p.carry[..n].clone()
	p.carry = p.carry[n..].clone()
	return out
}

// read_frame returns one frame's opcode and payload. A masked server frame is a
// protocol error, so it fails instead of being unmasked.
fn (mut p Peer) read_frame() !(u8, []u8) {
	head := p.read_exact(2)!
	opcode := head[0] & 0x0f
	if head[1] & 0x80 != 0 {
		return error('the server sent a masked frame')
	}
	mut len := int(head[1] & 0x7f)
	if len == 126 {
		ext := p.read_exact(2)!
		len = int(ext[0]) << 8 | int(ext[1])
	} else if len == 127 {
		ext := p.read_exact(8)!
		mut big := u64(0)
		for b in ext {
			big = (big << 8) | u64(b)
		}
		len = int(big)
	}
	payload := p.read_exact(len)!
	return opcode, payload
}

// read_event returns the next text message as the room's event.
fn (mut p Peer) read_event() !OutEvent {
	opcode, payload := p.read_frame()!
	assert opcode == 1, 'expected a text frame, got opcode ${opcode}'
	return json2.decode[OutEvent](payload.bytestr())!
}

// send_text sends one masked text frame, the shape a client frame has.
fn (mut p Peer) send_text(s string) ! {
	payload := s.bytes()
	mask := [u8(0x11), 0x22, 0x33, 0x44]
	mut frame := []u8{cap: payload.len + 8}
	frame << 0x81
	if payload.len < 126 {
		frame << 0x80 | u8(payload.len)
	} else {
		frame << 0x80 | 126
		frame << u8(payload.len >> 8)
		frame << u8(payload.len & 0xff)
	}
	frame << mask
	for i, b in payload {
		frame << b ^ mask[i & 3]
	}
	p.conn.write(frame)!
}

// send_event sends one event as JSON.
fn (mut p Peer) send_event(event InEvent) ! {
	p.send_text(json2.encode(event))!
}

fn (mut p Peer) close() {
	p.conn.close() or {}
}

fn test_a_message_reaches_every_member() {
	app, addr, done := start_chat()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut alice := dial(addr, '/chat/lobby')!
	alice.send_event(InEvent{
		event: 'join'
		nick:  'alice'
	})!
	joined := alice.read_event()!
	assert joined.event == 'presence', 'expected presence, got ${joined.event}'
	assert joined.nick == 'alice', 'expected alice, got ${joined.nick}'
	assert joined.online == 1, 'expected 1 online, got ${joined.online}'

	mut bob := dial(addr, '/chat/lobby')!
	bob.send_event(InEvent{
		event: 'join'
		nick:  'bob'
	})!
	// Both members see the join, the one that just arrived included.
	seen := alice.read_event()!
	assert seen.event == 'presence' && seen.nick == 'bob' && seen.online == 2, 'alice saw ${seen}'
	assert bob.read_event()!.online == 2

	bob.send_event(InEvent{
		event: 'msg'
		text:  'hello'
	})!
	to_alice := alice.read_event()!
	assert to_alice.event == 'msg', 'expected msg, got ${to_alice.event}'
	assert to_alice.nick == 'bob', 'expected bob, got ${to_alice.nick}'
	assert to_alice.text == 'hello', 'expected hello, got ${to_alice.text}'
	assert bob.read_event()!.text == 'hello'

	alice.close()
	bob.close()
}

fn test_a_socket_that_drops_without_a_leave_goes_offline() {
	app, addr, done := start_chat()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut alice := dial(addr, '/chat/lobby')!
	alice.send_event(InEvent{
		event: 'join'
		nick:  'alice'
	})!
	assert alice.read_event()!.online == 1

	mut bob := dial(addr, '/chat/lobby')!
	bob.send_event(InEvent{
		event: 'join'
		nick:  'bob'
	})!
	assert alice.read_event()!.online == 2

	// The socket goes away with no close frame and no `leave` event: the hub still
	// ends the connection, so the registry still drops the member.
	bob.close()
	left := alice.read_event()!
	assert left.event == 'left', 'expected left, got ${left.event}'
	assert left.nick == 'bob', 'expected bob, got ${left.nick}'
	assert left.online == 1, 'expected 1 online, got ${left.online}'

	alice.close()
}

fn test_an_unknown_room_is_refused_with_a_close_code() {
	app, addr, done := start_chat()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/chat/nope')!
	opcode, payload := peer.read_frame()!
	assert opcode == 8, 'expected a close frame, got opcode ${opcode}'
	assert payload.len >= 2, 'expected a close code, got ${payload.len} bytes'
	code := int(payload[0]) << 8 | int(payload[1])
	assert code == close_unknown_room, 'expected ${close_unknown_room}, got ${code}'
	peer.close()
}

fn test_a_message_before_a_join_is_refused() {
	app, addr, done := start_chat()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/chat/lobby')!
	peer.send_event(InEvent{
		event: 'msg'
		text:  'hello'
	})!
	refused := peer.read_event()!
	assert refused.event == 'error', 'expected error, got ${refused.event}'
	assert refused.text == 'join first', 'expected "join first", got ${refused.text}'
	peer.close()
}

fn test_a_malformed_message_is_refused_and_the_connection_stays_open() {
	app, addr, done := start_chat()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/chat/lobby')!
	peer.send_text('not json')!
	refused := peer.read_event()!
	assert refused.event == 'error', 'expected error, got ${refused.event}'
	assert refused.text == 'malformed message', 'expected "malformed message", got ${refused.text}'

	// The connection is still usable: one bad message is a caller's mistake, not a
	// reason to drop the member.
	peer.send_event(InEvent{
		event: 'join'
		nick:  'carol'
	})!
	assert peer.read_event()!.event == 'presence'
	peer.close()
}
