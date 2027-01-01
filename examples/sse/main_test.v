module main

import net
import time
import vix
import vix.http1
import vix.socket_server

// The stream is attached to the hub and the hub owns a descriptor, so the test
// speaks to a real socket: the in-process client cannot attach a connection.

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

fn start_sse() !(&vix.App, string, chan string) {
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

// Peer keeps the bytes a socket read returned past the delimiter, so a head and
// an event that share one segment are not lost.
struct Peer {
mut:
	conn  net.TcpConn
	carry []u8
}

fn dial(addr string, target string) !Peer {
	mut peer := Peer{
		conn: net.dial_tcp(addr)!
	}
	peer.conn.set_read_timeout(3 * time.second)
	peer.conn.write_string('GET ${target} HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\n\r\n')!
	return peer
}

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

fn (mut p Peer) close() {
	p.conn.close() or {}
}

fn test_a_stream_receives_the_initial_event_and_a_published_one() {
	app, addr, done := start_sse()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut stream := dial(addr, '/events')!
	head := stream.read_until('\r\n\r\n')!
	assert head.starts_with('HTTP/1.1 200'), head
	assert head.contains('Content-Type: text/event-stream'), head

	hello := stream.read_until('\n\n')!
	assert hello.contains('event: hello'), hello
	assert hello.contains('data: connected'), hello

	mut publish := net.dial_tcp(addr)!
	publish.set_read_timeout(3 * time.second)
	publish.write_string('POST /publish HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello')!
	mut reply := []u8{len: 1024}
	got := publish.read(mut reply)!
	assert got > 0, 'the publish route closed without a response'
	publish.close() or {}

	event := stream.read_until('\n\n')!
	assert event.contains('data: hello'), event
	stream.close()
}
