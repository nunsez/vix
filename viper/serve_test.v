module viper

#include <sys/socket.h>

import net
import strconv
import sync.stdatomic
import time
import vix

fn C.shutdown(fd int, how int) int

// The socket tests drive one connection through `serve_conn` and read the bytes
// that come back, so every assertion is about what a client sees. They do not go
// through `serve`, which would install signal handlers in the test process.
//
// The client writes its requests and half-closes its write side before the server
// runs, and `serve_conn` runs on the test thread: it reads the requests, answers
// them, and sees the end of the stream where the next request would start. One
// thread, no timing, and the bytes are the same ones a socket would carry.

struct SocketApp {}

// socket_app returns an application with the routes the tests call: one that
// answers a constant, one that echoes the request body and one that only a HEAD
// reaches.
fn socket_app() !&vix.App {
	app := vix.new(&SocketApp{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello')
		})!
		r.head('/head', fn (mut c vix.Ctx) ! {
			c.resp.text('hello')
		})!
		r.post('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.get('/slow', fn (mut c vix.Ctx) ! {
			time.sleep(150 * time.millisecond)
			c.resp.text('slow')
		})!
	})!
	return app
}

// serve_requests writes `requests` to one end of a socket pair, half-closes it and
// serves the connection on this thread. It returns every byte the transport wrote
// back, which is what the tests assert on.
fn serve_requests(app &vix.App, requests string, opts Options) !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	mut peer := net.dial_tcp('127.0.0.1:${port}')!
	mut server := listener.accept()!
	listener.close() or {}
	peer.set_read_timeout(5 * time.second)
	peer.write(requests.bytes())!
	// A half-close, not a close: the peer still reads the answer, while the
	// transport sees the end of the request stream after the bytes it was sent.
	C.shutdown(peer.sock.handle, C.SHUT_WR)
	serve_conn(app, server, opts.resolved(), vix.Limits{}.resolved(), &Server{
		opts:  opts.resolved()
		slots: map[int]&ConnSlot{}
	})
	return read_all(peer)
}

// read_all reads until the peer closes the connection.
fn read_all(c &net.TcpConn) !string {
	mut text := ''
	mut buf := []u8{len: 4096}
	for {
		// A peer that closed reads either zero bytes or an error: both end the
		// stream, which is all this reader needs to know.
		n := c.read(mut buf) or { return text }
		if n == 0 {
			return text
		}
		text += buf[..n].bytestr()
	}
}

// read_one reads one response and leaves whatever follows it in the socket, which
// is what a keep-alive connection needs: the stream does not end after a response.
fn read_one(c &net.TcpConn) !Response {
	mut text := ''
	mut buf := []u8{len: 4096}
	for {
		served := responses(text, true) or { []Response{} }
		if served.len > 0 {
			return served[0]
		}
		n := c.read(mut buf) or { return error('closed before a response: "${text}"') }
		if n == 0 {
			return error('closed before a response: "${text}"')
		}
		text += buf[..n].bytestr()
	}
}

// Response is what a client reads back: the head as it arrived and the body its
// framing declares. The tests assert on the status line and the body, not on the
// whole block, so a header the core adds does not make them brittle.
struct Response {
	head string
	body string
}

// status returns the status line of the response.
fn (r Response) status() string {
	return r.head.all_before('\r\n')
}

// responses splits the bytes of `text` into the responses they carry: each head
// ends at the blank line and the body follows its `Content-Length`. A HEAD response
// declares a length and sends no body, so `with_body` says whether to expect one.
fn responses(text string, with_body bool) ![]Response {
	mut out := []Response{}
	mut at := 0
	for at < text.len {
		head_end := text[at..].index('\r\n\r\n') or {
			return error('a response head is not terminated: "${text[at..]}"')
		}
		head := text[at..at + head_end + 4]
		length := if with_body { head_length(head) } else { 0 }
		start := at + head_end + 4
		if start + length > text.len {
			return error('a response body is shorter than its Content-Length')
		}
		out << Response{
			head: head
			body: text[start..start + length]
		}
		at = start + length
	}
	return out
}

// head_length returns the body length a response head declares, or zero.
fn head_length(head string) int {
	for line in head.split('\r\n') {
		lowered := line.to_lower()
		if lowered.starts_with('content-length:') {
			value := lowered.all_after(':').trim_space()
			return strconv.parse_int(value, 10, 32) or { 0 }
		}
	}
	return 0
}

// ok_hello asserts that `r` is the 200 the `/hello` route answers with.
fn ok_hello(r Response) ! {
	assert r.status() == 'HTTP/1.1 200 OK', r.head
	assert r.body == 'hello', r.head
}

fn test_keep_alive_serves_two_requests() {
	app := socket_app()!
	text := serve_requests(app, 'GET /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n',
		Options{})!
	served := responses(text, true)!
	assert served.len == 2, text
	ok_hello(served[0])!
	ok_hello(served[1])!
}

fn test_a_second_request_after_a_body_is_served() {
	app := socket_app()!
	text := serve_requests(app, 'POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhelloGET /hello HTTP/1.1\r\nHost: a\r\n\r\n',
		Options{})!
	served := responses(text, true)!
	assert served.len == 2, text
	ok_hello(served[0])!
	ok_hello(served[1])!
}

fn test_connection_close_ends_the_connection() {
	app := socket_app()!
	// The transport closes after the first response, so the second request in the
	// buffer is never read.
	text := serve_requests(app, 'GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n',
		Options{})!
	served := responses(text, true)!
	assert served.len == 1, text
	ok_hello(served[0])!
	assert served[0].head.to_lower().contains('connection: close'), served[0].head
}

fn test_a_bare_lf_is_a_bad_request() {
	app := socket_app()!
	text := serve_requests(app, 'GET /hello HTTP/1.1\nHost: a\r\n\r\n', Options{})!
	served := responses(text, true)!
	assert served.len == 1, text
	assert served[0].status() == 'HTTP/1.1 400 Bad Request', served[0].head
	assert served[0].body.contains('a line ends with a bare LF'), served[0].body
}

fn test_a_content_length_body_reaches_the_handler() {
	app := socket_app()!
	text := serve_requests(app, 'POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello',
		Options{})!
	served := responses(text, true)!
	assert served.len == 1, text
	ok_hello(served[0])!
}

fn test_a_chunked_body_reaches_the_handler() {
	app := socket_app()!
	text := serve_requests(app, 'POST /echo HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n',
		Options{})!
	served := responses(text, true)!
	assert served.len == 1, text
	ok_hello(served[0])!
}

fn test_an_unknown_path_is_a_404() {
	app := socket_app()!
	text := serve_requests(app, 'GET /missing HTTP/1.1\r\nHost: a\r\n\r\n', Options{})!
	served := responses(text, true)!
	assert served.len == 1, text
	assert served[0].status() == 'HTTP/1.1 404 Not Found', served[0].head
}

fn test_a_head_request_has_no_body() {
	app := socket_app()!
	text := serve_requests(app, 'HEAD /head HTTP/1.1\r\nHost: a\r\n\r\n', Options{})!
	// A HEAD response declares the length of the body it would have sent and
	// sends none.
	served := responses(text, false)!
	assert served.len == 1, text
	assert served[0].status() == 'HTTP/1.1 200 OK', served[0].head
	assert served[0].head.contains('Content-Length: 5'), served[0].head
}

// Flag is a value a spawned loop sets when it returns, so a test waits for it
// without a channel.
struct Flag {
mut:
	set u64
}

// free_addr binds a port, reads it and gives it back, so a test can start a server
// on an address it knows.
fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	listener.close() or {}
	return '127.0.0.1:${port}'
}

// start_server runs the accept loop on its own thread and returns the server and
// the flag that is set when the loop returns.
fn start_server(app &vix.App) !(&Server, &Flag) {
	mut s := &Server{
		opts:  Options{}.resolved()
		slots: map[int]&ConnSlot{}
	}
	mut flag := &Flag{}
	opts := vix.Options{
		addr:             free_addr()!
		shutdown_timeout: 2 * time.second
		limits:           vix.Limits{}.resolved()
	}
	spawn fn [s, app, opts, flag] () {
		s.run(app, opts) or {}
		stdatomic.store_u64(&flag.set, 1)
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	return s, flag
}

fn test_the_accept_loop_serves_two_clients_and_stops() {
	app := socket_app()!
	mut s, flag := start_server(app)!
	mut first := net.dial_tcp(s.bound_addr())!
	mut second := net.dial_tcp(s.bound_addr())!
	first.set_read_timeout(5 * time.second)
	second.set_read_timeout(5 * time.second)
	first.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n'.bytes())!
	second.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n'.bytes())!
	ok_hello(read_one(first)!)!
	ok_hello(read_one(second)!)!
	// Both connections are idle, so a shutdown closes them and returns at once.
	s.shutdown()!
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&flag.set) != 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert stdatomic.load_u64(&flag.set) != 0, 'the accept loop did not return'
	assert s.live() == 0, 'a connection survived the shutdown'
	first.close() or {}
	second.close() or {}
}

fn test_a_request_in_flight_finishes_before_the_shutdown_returns() {
	app := socket_app()!
	mut s, flag := start_server(app)!
	mut client := net.dial_tcp(s.bound_addr())!
	client.set_read_timeout(5 * time.second)
	client.write('GET /slow HTTP/1.1\r\nHost: a\r\n\r\n'.bytes())!
	// The handler sleeps, so the request is in flight when the shutdown starts.
	time.sleep(30 * time.millisecond)
	s.shutdown()!
	served := read_one(client)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'slow', served.body
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&flag.set) != 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert s.live() == 0, 'a connection survived the shutdown'
	client.close() or {}
}

fn test_a_request_over_the_header_limit_is_refused() {
	app := socket_app()!
	mut request := 'GET /hello HTTP/1.1\r\n'
	for i in 0 .. 5 {
		request += 'X-Pad-${i}: ${'a'.repeat(64)}\r\n'
	}
	request += '\r\n'
	// One header more than the limit allows is refused before the handler runs.
	limits := vix.Limits{
		max_header_count: 3
		max_header_size:  64 * 1024
	}
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	mut peer := net.dial_tcp('127.0.0.1:${port}')!
	mut server := listener.accept()!
	listener.close() or {}
	peer.set_read_timeout(5 * time.second)
	peer.write(request.bytes())!
	C.shutdown(peer.sock.handle, C.SHUT_WR)
	serve_conn(app, server, Options{}.resolved(), limits, &Server{
		opts:  Options{}.resolved()
		slots: map[int]&ConnSlot{}
	})
	text := read_all(peer)!
	served := responses(text, true)!
	assert served.len == 1, text
	assert served[0].status() == 'HTTP/1.1 431 Request Header Fields Too Large', served[0].head
}
