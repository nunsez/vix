module main

import crypto.sha1
import encoding.base64
import net
import time
import vix
import vix.http1
import vix.socket_server

// The connection is attached to the hub and the hub owns a descriptor, so the
// test speaks to a real socket: the in-process client cannot attach a connection.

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

fn start_ws() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app, _ := build()!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// key is 16 bytes, the length Sec-WebSocket-Key has to decode to.
const key = 'vix-ws-test-0001'

// ws_guid is the RFC 6455 constant the accept key is derived from.
const ws_guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

// Peer is the test-side WebSocket client: the handshake, masked frames out and
// unmasked frames in. A carry buffer keeps bytes a read returned past the frame.
struct Peer {
mut:
	conn  net.TcpConn
	carry []u8
}

fn dial(addr string, path string) !Peer {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(3 * time.second)
	mut peer := Peer{
		conn: conn
	}
	encoded := base64.encode(key.bytes())
	peer.conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${encoded}\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	head := peer.read_head()!
	assert head.starts_with('HTTP/1.1 101'), head
	accept := base64.encode(sha1.sum((encoded + ws_guid).bytes()))
	assert head.contains('Sec-WebSocket-Accept: ${accept}'), 'expected accept ${accept}, got "${head}"'
	return peer
}

fn (mut p Peer) fill() ! {
	mut buf := []u8{len: 4096}
	got := p.conn.read(mut buf)!
	if got <= 0 {
		return error('the connection closed')
	}
	p.carry << buf[..got]
}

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

fn (mut p Peer) read_exact(n int) ![]u8 {
	for p.carry.len < n {
		p.fill()!
	}
	out := p.carry[..n].clone()
	p.carry = p.carry[n..].clone()
	return out
}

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
	}
	payload := p.read_exact(len)!
	return opcode, payload
}

fn (mut p Peer) send_frame(opcode u8, payload []u8) ! {
	mask := [u8(0x11), 0x22, 0x33, 0x44]
	mut frame := []u8{cap: payload.len + 8}
	frame << 0x80 | opcode
	frame << 0x80 | u8(payload.len)
	frame << mask
	for i, b in payload {
		frame << b ^ mask[i & 3]
	}
	p.conn.write(frame)!
}

fn (mut p Peer) close() {
	p.conn.close() or {}
}

fn test_websocket_echoes_text_and_binary() {
	app, addr, done := start_ws()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/ws')!

	welcome_opcode, welcome := peer.read_frame()!
	assert welcome_opcode == 1, 'expected a text frame, got opcode ${welcome_opcode}'
	assert welcome.bytestr() == 'welcome, 1 online', welcome.bytestr()

	peer.send_frame(1, 'hi'.bytes())!
	reply_opcode, reply := peer.read_frame()!
	assert reply_opcode == 1, 'expected a text frame, got opcode ${reply_opcode}'
	assert reply.bytestr() == 'echo #1: hi', reply.bytestr()

	peer.send_frame(2, [u8(1), 2, 3])!
	binary_opcode, binary := peer.read_frame()!
	assert binary_opcode == 2, 'expected a binary frame, got opcode ${binary_opcode}'
	assert binary == [u8(1), 2, 3], '${binary}'

	peer.close()
}
