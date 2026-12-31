module main

import io
import net
import time
import vix
import vix.http1
import vix.socket_server

// The protocol runs on the hub and the hub owns a descriptor, so the test speaks
// to a real socket: the in-process client cannot attach a connection.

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

// start_frames serves the example's own routes on a free port.
fn start_frames() !(&vix.App, string, chan string) {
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

// Peer is the test-side client. A read that goes past what the test asked for
// keeps the rest, so a frame that arrives beside the switch head cannot be lost.
struct Peer {
mut:
	conn  net.TcpConn
	carry []u8
}

// dial opens `path` and consumes the switch head.
fn dial(addr string, path string) !Peer {
	mut peer := Peer{
		conn: net.dial_tcp(addr)!
	}
	peer.conn.set_read_timeout(2 * time.second)
	peer.conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head := peer.read_until('\r\n\r\n')!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols'), head
	assert head.contains('Upgrade: vix-frame'), head
	assert head.contains('Connection: Upgrade'), head
	return peer
}

// read_until reads up to `delim` and returns the bytes before it.
fn (mut p Peer) read_until(delim string) !string {
	mut acc := p.carry.clone()
	p.carry = []u8{}
	for {
		idx := acc.bytestr().index(delim) or { -1 }
		if idx >= 0 {
			p.carry = acc[idx + delim.len..].clone()
			return acc[..idx].bytestr()
		}
		mut buf := []u8{len: 1024}
		n := p.conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed before ${delim}')
		}
		acc << buf[..n]
	}
}

// read_n reads exactly `n` bytes. Each read asks only for the bytes still
// missing, so it cannot take the start of the next frame.
fn (mut p Peer) read_n(n int) ![]u8 {
	mut out := []u8{cap: n}
	take := if p.carry.len < n { p.carry.len } else { n }
	out << p.carry[..take]
	p.carry = p.carry[take..].clone()
	for out.len < n {
		mut buf := []u8{len: n - out.len}
		got := p.conn.read(mut buf)!
		if got <= 0 {
			return error('connection closed after ${out.len} of ${n} bytes')
		}
		out << buf[..got]
	}
	return out
}

// read_frame reads one frame and returns its payload, opcode first.
fn (mut p Peer) read_frame() ![]u8 {
	head := p.read_n(frame_head)!
	return p.read_n(be32(head))
}

// write sends bytes.
fn (mut p Peer) write(data []u8) ! {
	p.conn.write(data)!
}

// assert_closed reads one byte and asserts that the peer ended the stream, so a
// read that timed out is a failure and not a silent pass.
fn (mut p Peer) assert_closed() {
	assert p.carry.len == 0, 'the server sent ${p.carry.len} more bytes instead of closing'
	mut b := []u8{len: 1}
	if got := p.conn.read(mut b) {
		assert false, 'the server sent ${got} more bytes instead of closing'
	} else {
		assert err is io.Eof, 'expected io.Eof, got ${err.msg()}'
	}
}

fn (mut p Peer) close() {
	p.conn.close() or {}
}

fn test_frames_round_trip_across_a_split() {
	app, addr, done := start_frames()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/frame')!

	peer.write(frame([op_echo, `h`, `i`]))!
	assert peer.read_frame()! == [op_echo, `h`, `i`]

	// The same frame in two writes: the decoder holds the partial frame and joins
	// it, so the reply is identical.
	split := frame([op_echo, `h`, `e`, `l`, `l`, `o`])
	peer.write(split[..2])!
	// The pause makes the split certain: the loop reads the first half on its own,
	// so the decoder's buffer is what joins the frame.
	time.sleep(20 * time.millisecond)
	peer.write(split[2..])!
	assert peer.read_frame()! == [op_echo, `h`, `e`, `l`, `l`, `o`]

	// Two frames in one write are answered in order.
	mut both := frame([op_ping])
	both << frame([op_echo, `x`])
	peer.write(both)!
	assert peer.read_frame()! == [op_ping]
	assert peer.read_frame()! == [op_echo, `x`]
	peer.close()
}

fn test_an_unknown_opcode_closes_the_connection() {
	app, addr, done := start_frames()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/frame')!
	peer.write(frame([u8(0x7f)]))!
	peer.assert_closed()
	peer.close()
}

fn test_a_length_over_the_limit_closes_the_connection() {
	app, addr, done := start_frames()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/frame')!
	// Only the length field, and a length no payload could justify: the decoder
	// rejects it before it waits for bytes it would have to buffer.
	peer.write([u8(0xff), 0xff, 0xff, 0xff])!
	peer.assert_closed()
	peer.close()
}
