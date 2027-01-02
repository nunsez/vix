module http1

import net
import time
import vix
import vix.socket_server

// The socket test of the trusted-proxy seam: the core decides whether to read a
// forwarding header, and what it decides with is the peer the transport reported.
// The tests drive that through a real socket, so a transport that stopped filling
// `RawRequest.remote_addr` would fail here and not only in the core's unit tests.

// TrustState is the application state of these tests. The framework does not read
// it; the application needs a pointer so its routes have the shape of a real one.
@[heap]
struct TrustState {}

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn serve_trust(mut app vix.App, addr string, done chan string) {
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

// start_app serves an application that answers the client address it resolved, with
// `trusted` as its `socket_server.Options.trusted_proxy`. A port taken between `free_addr` and
// the bind makes `run` return an error; that attempt is retried with a fresh app.
fn start_app(trusted []string) !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		mut app := vix.new(&TrustState{})
		if trusted.len > 0 {
			app.configure(trusted_proxy: trusted)
		}
		app.routes(fn (mut r vix.Router) ! {
			r.get('/ip', fn (mut c vix.Ctx) ! {
				c.resp.text(c.req.client_ip() or { 'none' })
			})!
		})!
		addr := free_addr()!
		mut done := chan string{}
		spawn serve_trust(mut app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// ask sends one request with the given forwarding headers and returns the body.
// The request closes the connection, so the body is everything up to the peer's
// close and the caller does not parse a length.
fn ask(addr string, forwarded string, real string) !string {
	mut conn := net.dial_tcp(addr)!
	defer {
		conn.close() or {}
	}
	conn.set_read_timeout(5 * time.second)
	mut request := 'GET /ip HTTP/1.1\r\nHost: ${addr}\r\nConnection: close\r\n'
	if forwarded != '' {
		request += 'X-Forwarded-For: ${forwarded}\r\n'
	}
	if real != '' {
		request += 'X-Real-IP: ${real}\r\n'
	}
	request += '\r\n'
	conn.write_string(request)!
	mut acc := []u8{}
	mut buf := []u8{len: 1024}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		acc << buf[..n]
	}
	text := acc.bytestr()
	head_end := text.index('\r\n\r\n') or { return error('no head in "${text}"') }
	return text[head_end + 4..]
}

fn test_a_trusted_peer_is_answered_with_the_chain_it_forwarded() {
	app, addr, done := start_app(['127.0.0.1/32'])!
	one := ask(addr, '198.51.100.4', '')!
	assert one == '198.51.100.4', 'expected the forwarded client, got "${one}"'
	// The chain is walked from the right, where the nearest proxy appended.
	two := ask(addr, '203.0.113.9, 198.51.100.4', '')!
	assert two == '198.51.100.4', 'expected the nearest untrusted hop, got "${two}"'
	// A chain of trusted hops only falls back to `X-Real-IP`.
	three := ask(addr, '127.0.0.1', '192.0.2.7')!
	assert three == '192.0.2.7', 'expected X-Real-IP, got "${three}"'
	// With no header at all the peer answers, as it does for every request.
	peer := ask(addr, '', '')!
	assert peer == '127.0.0.1', 'expected the peer, got "${peer}"'
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

fn test_an_untrusted_peer_is_answered_with_itself() {
	app, addr, done := start_app([]string{})!
	// Anyone can write a forwarding header, so a peer outside the list is the
	// client and the header is not read.
	got := ask(addr, '198.51.100.4', '192.0.2.7')!
	assert got == '127.0.0.1', 'expected the peer, got "${got}"'
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

fn test_remote_addr_survives_keep_alive_requests() {
	app, addr, done := start_app([]string{})!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	defer {
		conn.close() or {}
	}
	conn.set_read_timeout(5 * time.second)
	request := 'GET /ip HTTP/1.1\r\nHost: ${addr}\r\n\r\n'
	for i in 0 .. 2 {
		conn.write_string(request)!
		mut head := []u8{}
		mut buf := []u8{len: 1}
		for {
			n := conn.read(mut buf)!
			if n <= 0 {
				assert false, 'connection closed on request ${i}'
			}
			head << buf[..n]
			if head.len >= 4 && head[head.len - 4..].bytestr() == '\r\n\r\n' {
				break
			}
		}
		mut body := []u8{}
		mut chunk := []u8{len: 64}
		for body.len < 9 {
			n := conn.read(mut chunk)!
			if n <= 0 {
				break
			}
			body << chunk[..n]
		}
		assert body.bytestr() == '127.0.0.1', 'request ${i}: expected the peer, got "${body.bytestr()}"'
	}
}
