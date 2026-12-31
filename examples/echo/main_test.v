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

// start_echo serves the example's own routes on a free port.
fn start_echo() !(&vix.App, string, chan string) {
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
// keeps the rest, so a server that writes the switch head and the greeting in one
// segment cannot lose the greeting.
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
	assert head.contains('Upgrade: line'), head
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

// write sends one request or command.
fn (mut p Peer) write(data []u8) ! {
	p.conn.write(data)!
}

// write_string sends text.
fn (mut p Peer) write_string(s string) ! {
	p.conn.write_string(s)!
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

fn test_lines_round_trip_and_quit_closes() {
	app, addr, done := start_echo()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/echo')!
	assert peer.read_until('\n')! == usage

	peer.write_string('PING\n')!
	assert peer.read_until('\n')! == 'PONG'

	peer.write_string('PING\r\n')!
	assert peer.read_until('\n')! == 'PONG'

	// A `\r\n` split across two writes is one terminator, not a `\r` left in the
	// command.
	peer.write_string('PING\r')!
	time.sleep(20 * time.millisecond)
	peer.write_string('\n')!
	assert peer.read_until('\n')! == 'PONG'

	// A command split across two writes is one command: the decoder keeps the
	// partial line and joins it with the rest.
	peer.write_string('ECHO hel')!
	// The pause makes the split certain: the loop reads the first half on its own,
	// so the decoder's buffer is what joins the command.
	time.sleep(20 * time.millisecond)
	peer.write_string('lo\n')!
	assert peer.read_until('\n')! == 'hello'

	// Two commands in one write are both answered, in order.
	peer.write_string('PING\nECHO two\n')!
	assert peer.read_until('\n')! == 'PONG'
	assert peer.read_until('\n')! == 'two'

	peer.write_string('NOPE\n')!
	assert peer.read_until('\n')! == 'ERR unknown command'

	peer.write_string('QUIT\n')!
	assert peer.read_until('\n')! == 'bye'
	peer.assert_closed()
	peer.close()
}

fn test_a_line_over_the_limit_closes_the_connection() {
	app, addr, done := start_echo()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut peer := dial(addr, '/echo')!
	assert peer.read_until('\n')! == usage
	// No terminator at all: the decoder's buffer is what the limit protects.
	peer.write_string('X'.repeat(max_line + 1))!
	peer.assert_closed()
	peer.close()
}
