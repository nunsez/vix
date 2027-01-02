module http1

#include <sys/socket.h>

import io
import net
import os
import strconv
import sync.stdatomic
import time
import vix
import vix.socket_server

fn C.setsockopt(fd i32, level i32, opt i32, val voidptr, len u32) i32
fn C.recv(fd i32, buf voidptr, len uint, flags i32) i32

// set_socket_buffer sets one socket buffer option and fails loudly if the
// kernel rejects it, so a backpressure test cannot pass on a no-op.
fn set_socket_buffer(fd int, option int, bytes int) {
	mut size := bytes
	if C.setsockopt(fd, C.SOL_SOCKET, option, &size, u32(sizeof(int))) != 0 {
		panic('setsockopt ${option} failed')
	}
}

// The socket tests run the transport as a client sees it: a server on a real
// port, a client that writes bytes and reads the bytes that come back. They do
// not call the loop directly, so a change in how a connection is driven cannot
// pass a test the wire would fail.

struct SocketApp {}

// test_file_path is the file the `/file` route serves. The test writes it before
// it asks for it, so the bytes and their length are known on both sides.
const test_file_path = '/tmp/vix_serve_test_file.txt'

// test_missing_path names a file the test never writes, so the route that serves
// it answers the same way on every run.
const test_missing_path = '/tmp/vix_serve_test_missing_file.txt'

// test_empty_file_path is an existing file of zero bytes, so the empty-file
// response is distinct from the missing-file one.
const test_empty_file_path = '/tmp/vix_serve_test_empty_file.txt'

// socket_app returns the application the tests call: a route that answers a
// constant, one that echoes the request body, one that sleeps and one only a HEAD
// reaches.
fn socket_app() !&vix.App {
	app := vix.new(&SocketApp{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello')
		})!
		r.get('/handler-date', fn (mut c vix.Ctx) ! {
			c.resp.append_header_custom('Date', 'Mon, 01 Jan 2001 00:00:00 GMT')!
			c.resp.text('dated')
		})!
		r.head('/head', fn (mut c vix.Ctx) ! {
			c.resp.text('hello')
		})!
		r.post('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.post('/echo-view', fn (mut c vix.Ctx) ! {
			body := c.req.body_bytes()!
			c.resp.bytes_view(body)
		})!
		r.get('/big', fn (mut c vix.Ctx) ! {
			c.resp.text('x'.repeat(1024 * 1024))
		})!
		r.get('/slow', fn (mut c vix.Ctx) ! {
			time.sleep(150 * time.millisecond)
			c.resp.text('slow')
		})!
		r.get('/loop', fn (mut c vix.Ctx) ! {
			c.resp.text('${u64(c.serving_loop())}')
		})!
		r.get('/stream', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.Stream{
				produce: fn (mut w io.Writer) ! {
					w.write('one'.bytes())!
					w.write('two'.bytes())!
					w.write('three'.bytes())!
				}
			}
		})!
		r.head('/head-stream', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.Stream{
				produce: fn (mut w io.Writer) ! {
					w.write('never'.bytes())!
				}
			}
		})!
		r.get('/take', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nraw!'.bytes())!
		})!
		r.get('/file', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.File{
				path: test_file_path
			}
		})!
		r.head('/file', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.File{
				path: test_file_path
			}
		})!
		r.get('/file-range', fn (mut c vix.Ctx) ! {
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 6
				length: 5
			})
		})!
		r.head('/file-range', fn (mut c vix.Ctx) ! {
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 6
				length: 5
			})
		})!
		r.get('/file-open', fn (mut c vix.Ctx) ! {
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 6
			})
		})!
		r.get('/file-206', fn (mut c vix.Ctx) ! {
			c.resp.status = 206
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 6
				length: 5
			})
		})!
		r.get('/file-empty-slice', fn (mut c vix.Ctx) ! {
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 11
				length: 0
			})
		})!
		r.get('/file-empty', fn (mut c vix.Ctx) ! {
			c.resp.file(test_empty_file_path)
		})!
		r.get('/file-416', fn (mut c vix.Ctx) ! {
			c.resp.status = 416
			c.resp.file(test_file_path)
		})!
		r.get('/file-206-empty', fn (mut c vix.Ctx) ! {
			c.resp.status = 206
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 11
				length: 0
			})
		})!
		r.get('/file-negative', fn (mut c vix.Ctx) ! {
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: -1
				length: 1
			})
		})!
		r.get('/file-past-end', fn (mut c vix.Ctx) ! {
			c.resp.file_range(test_file_path, vix.FileRange{
				offset: 6
				length: 99
			})
		})!
		r.get('/nofile', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.File{
				path: test_missing_path
			}
		})!
		r.get('/detach', fn (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbye'.bytes())!
		})!
		r.get('/take-dirty', fn (mut c vix.Ctx) ! {
			_ = c.req.header_custom('X-Test')
			c.resp.text('x'.repeat(64 * 1024))
			mut conn := c.takeover()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nraw!'.bytes())!
		})!
		r.get('/detach-dirty', fn (mut c vix.Ctx) ! {
			_ = c.req.header_custom('X-Test')
			c.resp.text('x'.repeat(64 * 1024))
			mut conn := c.detach()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbye'.bytes())!
		})!
	})!
	return app
}

// gated_app returns an app whose `/gate` handler announces that it is in flight
// and waits until the test releases it. A sleep cannot synchronize the two: a
// loaded runner can delay the test past the sleep or the handler past the
// shutdown.
fn gated_app(entered chan bool, release chan bool) !&vix.App {
	app := socket_app()!
	app.routes(fn [entered, release] (mut r vix.Router) ! {
		r.get('/gate', fn [entered, release] (mut c vix.Ctx) ! {
			entered <- true
			_ := <-release
			c.resp.text('slow')
		})!
	})!
	return app
}

// Flag is a value a spawned loop sets when it returns, so a test waits for it
// without a channel.
struct Flag {
mut:
	set u64
}

// Server is a running transport a test talks to.
struct TestServer {
mut:
	server &Server
	flag   &Flag
}

// free_addr binds a port, reads it and gives it back, so a test can start a server
// on an address it knows.
fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	listener.close() or {}
	return '127.0.0.1:${port}'
}

// start_server runs the accept loop on its own thread and waits for it to listen.
// `workers` is the number of loops, and zero lets the application decide.
fn start_server(app &vix.App, limits vix.Limits, workers int, opts socket_server.Options) !TestServer {
	mut server_opts := opts
	if server_opts.listen.len == 0 {
		server_opts.listen = socket_server.listen_for_test(free_addr()!)
	}
	mut s := new_server(server_opts.resolved())
	mut flag := &Flag{}
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          workers
		limits:           limits
	}
	spawn fn [s, app, app_opts, flag] () {
		s.run(app, app_opts) or {}
		stdatomic.store_u64(&flag.set, 1)
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	return TestServer{
		server: s
		flag:   flag
	}
}

// stop ends the server and waits for its loop to return.
fn (t TestServer) stop() ! {
	t.server.shutdown(2 * time.second)!
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&t.flag.set) != 0 {
			return
		}
		time.sleep(time.millisecond)
	}
	return error('the accept loop did not return')
}

// Client is a connection to the server and the bytes it has read but not yet
// consumed, so a response that arrived together with the next one is not lost.
struct Client {
mut:
	conn &net.TcpConn
	buf  string
}

// open connects to the server.
fn open(addr string) !Client {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	return Client{
		conn: conn
	}
}

// write sends bytes as the client wrote them.
fn (mut c Client) write(data string) ! {
	c.conn.write(data.bytes())!
}

// response reads until one whole response is in the buffer and returns it.
fn (mut c Client) response(head_only bool) !Response {
	for {
		served := responses(c.buf, !head_only) or { []Response{} }
		if served.len > 0 {
			c.buf = c.buf[served[0].head.len + served[0].body.len..]
			return served[0]
		}
		mut chunk := []u8{len: 4096}
		n := c.conn.read(mut chunk) or { return error('closed before a response: "${c.buf}"') }
		if n == 0 {
			return error('closed before a response: "${c.buf}"')
		}
		c.buf += chunk[..n].bytestr()
	}
}

// read_to_end reads until the server closes the connection, which is what a
// chunked response does: its framing says where the body ends, not how long it is.
fn (mut c Client) read_to_end() string {
	mut text := c.buf
	c.buf = ''
	mut chunk := []u8{len: 4096}
	for {
		n := c.conn.read(mut chunk) or { return text }
		if n == 0 {
			return text
		}
		text += chunk[..n].bytestr()
	}
}

// eof reports whether the server closed the connection with nothing left to read.
// A read that times out instead is not an end of stream, so it fails the test that
// expected the server to close.
fn (mut c Client) eof() bool {
	if c.buf.len > 0 {
		return false
	}
	mut chunk := []u8{len: 4096}
	n := c.conn.read(mut chunk) or {
		if err is io.Eof {
			return true
		}
		return false
	}
	return n == 0
}

// close ends the connection.
fn (mut c Client) close() {
	c.conn.close() or {}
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
// ends at the blank line and the body follows its `Content-Length`. A HEAD
// response declares a length and sends no body, so `with_body` says whether to
// expect one.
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
		if !with_body {
			// A HEAD response carries no body to skip, so the bytes after its head
			// belong to the next response and must not be parsed as this one.
			break
		}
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

fn test_new_builds_the_transport_for_app_run() {
	mut transport := new(
		listen:      socket_server.listen_for_test(free_addr()!)
		max_conns:   8
		read_buffer: 8192
	)
	transport.shutdown(time.second)!
}

fn test_max_conns_zero_is_unlimited_and_untracked() {
	resolved := socket_server.Options{}.resolved()
	assert resolved.max_conns == 0, 'expected unlimited by default, got ${resolved.max_conns}'
	assert socket_server.Options{
		max_conns: -1
	}.resolved().max_conns == 0, 'a negative limit must resolve to unlimited'
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(c.response(false)!)!
	assert t.server.live() == 0, 'an unlimited transport must not keep a connection counter'
	c.close()
	t.stop()!
}

// test_worker_listeners_follow_the_platform pins the listener topology:
// Linux gives every worker its own SO_REUSEPORT socket so accepts scale across
// loops, while a platform without balanced SO_REUSEPORT keeps one listener for
// the fallback accept loop. Shutdown closes every listener.
fn test_worker_listeners_follow_the_platform() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 2)!
	assert t.server.inner.test_workers_len() == 2
	$if linux {
		first := t.server.inner.test_worker_listener_fd(0)
		second := t.server.inner.test_worker_listener_fd(1)
		assert first >= 0 && second >= 0, 'both workers must have a listener'
		assert first != second, 'Linux workers must each bind their own SO_REUSEPORT listener'
	} $else {
		assert t.server.inner.test_server_listener_fd() >= 0, 'the fallback accept loop must have a listener'
		for i in 0 .. t.server.inner.test_workers_len() {
			assert t.server.inner.test_worker_listener_fd(i) == -1, 'workers must not own a listener on this platform'
		}
	}
	t.stop()!
	for i in 0 .. t.server.inner.test_workers_len() {
		assert t.server.inner.test_worker_listener_fd(i) == -1, 'shutdown must close every worker listener'
	}
	$if !linux {
		assert t.server.inner.test_server_listener_fd() == -1, 'shutdown must close the fallback listener'
	}
}

fn test_responses_carry_one_transport_date() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /handler-date HTTP/1.1\r\nHost: a\r\n\r\n')!
	first := c.response(false)!
	second := c.response(false)!
	c.close()
	t.stop()!
	assert first.head.count('Date:') == 1, first.head
	assert first.head.contains(' GMT\r\n'), first.head
	assert second.head.count('Date:') == 1, second.head
	assert !second.head.contains('2001'), second.head
	assert second.body == 'dated', second.head
}

fn test_keep_alive_serves_two_requests() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(c.response(false)!)!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_a_second_request_after_a_body_is_served() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhelloGET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(c.response(false)!)!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_connection_close_ends_the_connection() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	ok_hello(served)!
	assert served.head.to_lower().contains('connection: close'), served.head
	assert c.eof(), 'the server kept the connection open after Connection: close'
	c.close()
	t.stop()!
}

fn test_a_bare_lf_is_a_bad_request() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 400 Bad Request', served.head
	assert served.body.contains('a line ends with a bare LF'), served.body
	c.close()
	t.stop()!
}

fn test_expect_100_continue_is_answered_before_the_body() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n')!
	interim := c.response(false)!
	assert interim.status() == 'HTTP/1.1 100 Continue', interim.head
	c.write('hello')!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_a_content_length_body_reaches_the_handler() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello')!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_a_chunked_body_reaches_the_handler() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n')!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_many_small_chunks_do_not_hit_the_body_ceiling() {
	app := socket_app()!
	limits := vix.Limits{
		max_body_size:    1024
		max_header_count: 100
		max_header_size:  64 * 1024
	}
	t := start_server(app, limits, 0)!
	mut c := open(t.server.bound_addr())!
	mut req := 'POST /echo HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n'
	for _ in 0 .. 1024 {
		req += '1\r\na\r\n'
	}
	req += '0\r\n\r\n'
	c.write(req)!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body.len == 1024, 'expected the decoded body, got ${served.body.len} bytes'
	c.close()
	t.stop()!
}

fn test_a_request_split_across_two_writes_is_served_once() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	// The first write stops inside the head, so the loop answers nothing until the
	// rest of it arrives.
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nContent-Len')!
	time.sleep(20 * time.millisecond)
	c.write('gth: 5\r\n\r\nhello')!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_an_unknown_path_is_a_404() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /missing HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 404 Not Found', served.head
	c.close()
	t.stop()!
}

fn test_a_head_request_has_no_body() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('HEAD /head HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(true)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.head.contains('Content-Length: 5'), served.head
	c.close()
	t.stop()!
}

fn test_head_falls_back_to_a_get_route_without_a_body() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('HEAD /hello HTTP/1.1\r\nHost: a\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(true)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.head.contains('Content-Length: 5'), served.head
	// The GET response follows immediately: a body on the HEAD response would
	// break its framing.
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_a_connection_over_the_limit_is_refused() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1, max_conns: 1)!
	mut first := open(t.server.bound_addr())!
	first.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(first.response(false)!)!
	// The first connection is being served, so the second one is over the limit and
	// is answered without ever entering a loop.
	mut second := open(t.server.bound_addr())!
	second.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := second.response(false)!
	assert served.status() == 'HTTP/1.1 503 Service Unavailable', served.head
	second.close()
	first.close()
	t.stop()!
}

fn test_max_conns_is_enforced_for_simultaneous_accepts() {
	entered := chan bool{}
	release := chan bool{cap: 1}
	defer {
		_ := release.try_push(true)
	}
	app := gated_app(entered, release)!
	t := start_server(app, vix.Limits{}.resolved(), 1, max_conns: 2)!
	mut slow := open(t.server.bound_addr())!
	slow.write('GET /gate HTTP/1.1\r\nHost: a\r\n\r\n')!
	_ := <-entered
	// The worker is inside the slow handler, so it cannot attach the connections
	// the accept loop takes while it is blocked. The limit has to be reserved by
	// the accept loop itself or every one of them passes the check.
	n := 8
	mut clients := []Client{cap: n}
	for _ in 0 .. n {
		clients << open(t.server.bound_addr())!
	}
	for mut c in clients {
		c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n') or {}
	}
	release <- true
	slow_reply := slow.response(false)!
	assert slow_reply.status().contains('200'), slow_reply.head
	mut served := 0
	mut refused := 0
	for mut c in clients {
		r := c.response(false)!
		if r.status().contains('200') {
			served++
		} else if r.status().contains('503') {
			refused++
		} else {
			assert false, 'unexpected response: ${r.status()}'
		}
		c.close()
	}
	slow.close()
	assert served == 1, 'expected exactly one extra connection served, got ${served}'
	assert refused == n - 1, 'expected ${n - 1} refusals, got ${refused}'
	t.stop()!
}

fn test_pipelined_requests_continue_after_the_write_buffer_is_drained() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1, write_buffer: 1)!
	mut c := open(t.server.bound_addr())!
	c.conn.set_read_timeout(500 * time.millisecond)
	mut batch := ''
	for _ in 0 .. 8 {
		batch += 'GET /hello HTTP/1.1\r\nHost: a\r\n\r\n'
	}
	c.write(batch)!
	for i in 0 .. 8 {
		served := c.response(false)!
		assert served.status() == 'HTTP/1.1 200 OK', 'request ${i}: ${served.head}'
		assert served.body == 'hello', 'request ${i}: expected hello, got ${served.body}'
	}
	c.close()
	t.stop()!
}

fn test_an_error_response_survives_backpressure() {
	app := socket_app()!
	limits := vix.Limits{
		max_header_size: 1024
	}.resolved()
	t := start_server(app, limits, 1, write_buffer: 1024)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /big HTTP/1.1\r\nHost: a\r\n\r\n')!
	// Let the large response fill the socket send buffer while the peer is not
	// reading, then make the parser refuse the next request. The refusal is
	// queued behind the pending bytes and must survive until the peer drains them.
	time.sleep(20 * time.millisecond)
	big_header := 'a'.repeat(2048)
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\nX-Big: ${big_header}\r\n\r\n') or {}
	text := c.read_to_end()
	assert text.contains('431 Request Header Fields Too Large'), 'the 431 response was lost under backpressure'
	c.close()
	t.stop()!
}

// test_a_borrowed_response_survives_a_partial_write_and_pipelining drives the
// scatter-gather path with a body larger than the socket takes at once: the
// remainder must be copied into the owned output buffer before the request read
// buffer is reused, and a second pipelined response must stay in order.
fn test_a_borrowed_response_survives_a_partial_write_and_pipelining() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1, write_buffer: 1024)!
	mut c := open(t.server.bound_addr())!
	body := 'x'.repeat(256 * 1024)
	request := 'POST /echo-view HTTP/1.1\r\nHost: a\r\nContent-Length: ${body.len}\r\n\r\n${body}'
	c.write(request + request)!
	for i in 0 .. 2 {
		served := c.response(false)!
		assert served.status() == 'HTTP/1.1 200 OK', 'request ${i}: ${served.head}'
		assert served.body.len == body.len, 'request ${i}: body length ${served.body.len}'
		assert served.body == body, 'request ${i}: the borrowed body was corrupted'
	}
	c.close()
	t.stop()!
}

// test_takeover_and_detach_clear_the_request_context covers the upgrade paths
// WebSocket and SSE use: a handler that built a large body and materialized
// request headers before detaching or taking the connection leaves no response
// body, borrowed slices or raw views behind on the recycled connection.
fn test_takeover_and_detach_clear_the_request_context() {
	for route in ['/take-dirty', '/detach-dirty'] {
		app := socket_app()!
		t := start_server(app, vix.Limits{}.resolved(), 1)!
		mut c := open(t.server.bound_addr())!
		c.write('GET ${route} HTTP/1.1\r\nHost: a\r\nX-Test: value\r\n\r\n')!
		served := c.response(false)!
		assert served.status() == 'HTTP/1.1 200 OK', served.head
		expected := if route == '/take-dirty' { 'raw!' } else { 'bye' }
		assert served.body == expected, served.body
		time.sleep(10 * time.millisecond)
		assert t.server.inner.test_worker_conns(0).len == 0, '${route} left its connection in the loop'
		mut pw := unsafe { &Worker(t.server.inner.test_worker_proto_worker(0)) }
		assert pw.free.len >= 1, '${route} did not recycle its connection object'
		conn := pw.free[pw.free.len - 1]
		assert conn.ctx.resp.body is vix.Text
		assert conn.ctx.resp.headers.len == 0 && conn.ctx.resp.body_buf.len == 0
		assert conn.ctx.req.params.len == 0 && conn.ctx.req.headers.len == 0
			&& conn.ctx.req.state.len == 0
		assert conn.st.raw.method.len == 0 && conn.st.raw.path.len == 0
			&& conn.st.raw.query.len == 0 && conn.st.raw.headers.len == 0
		c.close()
		t.stop()!
	}
}

fn test_a_body_larger_than_the_read_buffer_is_served() {
	app := socket_app()!
	// The transport reads one default buffer at a time, so a body over it grows the
	// buffer instead of being refused: the limit is the application's, not the
	// buffer's.
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	body := 'a'.repeat(200 << 10)
	mut c := open(t.server.bound_addr())!
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: ${body.len}\r\n\r\n' + body)!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body.len == body.len, 'the echoed body is ${served.body.len} bytes'
	c.close()
	t.stop()!
}

fn test_a_body_over_the_limit_is_refused_before_it_is_read() {
	app := socket_app()!
	limits := vix.Limits{
		max_body_size:    1024
		max_header_count: 100
		max_header_size:  64 * 1024
	}
	t := start_server(app, limits, 0)!
	mut c := open(t.server.bound_addr())!
	// The head alone declares a body over the limit, and the client never sends it:
	// the answer must not wait for bytes that will not come.
	c.write('POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 4096\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 413 Payload Too Large', served.head
	assert served.body.contains('larger than 1024 bytes'), served.body
	c.close()
	t.stop()!
}

fn test_a_request_over_the_header_limit_is_refused() {
	app := socket_app()!
	// One header more than the limit allows is refused before the handler runs.
	limits := vix.Limits{
		max_header_count: 3
		max_header_size:  64 * 1024
	}
	t := start_server(app, limits, 0)!
	mut request := 'GET /hello HTTP/1.1\r\n'
	for i in 0 .. 5 {
		request += 'X-Pad-${i}: ${'a'.repeat(64)}\r\n'
	}
	request += '\r\n'
	mut c := open(t.server.bound_addr())!
	c.write(request)!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 431 Request Header Fields Too Large', served.head
	c.close()
	t.stop()!
}

fn test_a_header_block_at_the_limit_plus_a_request_line_is_served() {
	app := socket_app()!
	// The read buffer starts at 4096 bytes, and this head is 4103 bytes: the
	// header block itself is exactly at max_header_size, so the ceiling must leave
	// room for the request line before it decides the head is too large.
	max_header_size := 4080
	limits := vix.Limits{
		max_body_size:    1 << 20
		max_header_count: 100
		max_header_size:  max_header_size
	}
	t := start_server(app, limits, 0)!
	prefix := 'Host: a\r\nX-Pad: '
	header_block := prefix + 'a'.repeat(max_header_size - prefix.len - 2) + '\r\n'
	assert header_block.len == max_header_size
	request := 'GET /hello HTTP/1.1\r\n' + header_block + '\r\n'
	mut c := open(t.server.bound_addr())!
	c.write(request)!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'hello', served.body
	c.close()
	t.stop()!
}

fn test_two_workers_serve_two_requests_at_once() {
	entered := chan bool{}
	release := chan bool{cap: 2}
	defer {
		_ := release.try_push(true)
		_ := release.try_push(true)
	}
	app := gated_app(entered, release)!
	t := start_server(app, vix.Limits{}.resolved(), 2)!
	// Connections are accepted by the loops themselves and the kernel decides
	// which loop gets which connection, so open keep-alive clients until one sits
	// on each loop (the `/loop` route names the loop that served it).
	mut first := open(t.server.bound_addr())!
	first.write('GET /loop HTTP/1.1\r\nHost: a\r\n\r\n')!
	first_loop := first.response(false)!.body
	mut second := first
	mut found := false
	for _ in 0 .. 127 {
		mut c := open(t.server.bound_addr())!
		c.write('GET /loop HTTP/1.1\r\nHost: a\r\n\r\n')!
		loop_id := c.response(false)!.body
		if loop_id != first_loop {
			second = c
			found = true
			break
		}
		c.close()
	}
	assert found, 'no connection reached the second worker'
	first.write('GET /gate HTTP/1.1\r\nHost: a\r\n\r\n')!
	second.write('GET /gate HTTP/1.1\r\nHost: a\r\n\r\n')!
	// The handler blocks until released, so the second entry proves both loops
	// serve at once without depending on how fast a loaded runner wakes a sleep.
	_ := <-entered
	mut both := false
	select {
		_ := <-entered {
			both = true
		}
		5 * time.second {
		}
	}
	if !both {
		release <- true
		first.close()
		second.close()
		t.stop()!
	}
	assert both, 'the second worker did not enter its handler while the first was blocked'
	release <- true
	release <- true
	first_reply := first.response(false)!
	second_reply := second.response(false)!
	assert first_reply.body == 'slow', first_reply.body
	assert second_reply.body == 'slow', second_reply.body
	first.close()
	second.close()
	t.stop()!
}

// write_test_file puts a known body where the `/file` route looks for it.
fn write_test_file() ! {
	os.write_file(test_file_path, 'hello world')!
}

fn test_a_file_body_is_sent_with_its_length() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.head.contains('Content-Length: 11'), served.head
	assert served.head.contains('Accept-Ranges: bytes'), served.head
	assert served.body == 'hello world', served.body
	time.sleep(10 * time.millisecond)
	conns := t.server.inner.test_worker_conns(0)
	assert conns.len == 1
	for snap in conns {
		assert !snap.read_held && !snap.out_held
		conn := unsafe { &Conn(snap.proto_ptr) }
		assert conn.ctx.resp.body is vix.Text
		assert conn.ctx.resp.headers.len == 0 && conn.ctx.resp.body_buf.len == 0
		assert conn.ctx.req.params.len == 0 && conn.ctx.req.headers.len == 0
			&& conn.ctx.req.state.len == 0
	}
	// A file response leaves the connection in the loop, so the next request on it
	// is served as usual.
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_a_range_of_a_file_is_a_206() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file HTTP/1.1\r\nHost: a\r\nRange: bytes=6-10\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 206 Partial Content', served.head
	assert served.head.contains('Content-Range: bytes 6-10/11'), served.head
	assert served.body == 'world', served.body
	c.close()
	t.stop()!
}

fn test_a_suffix_range_of_a_file_is_a_206() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file HTTP/1.1\r\nHost: a\r\nRange: bytes=-5\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 206 Partial Content', served.head
	assert served.head.contains('Content-Range: bytes 6-10/11'), served.head
	assert served.body == 'world', served.body
	c.close()
	t.stop()!
}

fn test_an_unsatisfiable_range_is_a_416() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file HTTP/1.1\r\nHost: a\r\nRange: bytes=99-\r\n\r\n')!
	served := c.response(true)!
	assert served.status() == 'HTTP/1.1 416 Range Not Satisfiable', served.head
	assert served.head.contains('Content-Range: bytes */11'), served.head
	c.close()
	t.stop()!
}

fn test_a_stale_if_range_sends_the_whole_file() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	// The handler wrote no validator, so a conditional range cannot be proven to
	// name the same file and the whole representation answers it.
	c.write('GET /file HTTP/1.1\r\nHost: a\r\nRange: bytes=0-4\r\nIf-Range: "v1"\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'hello world', served.body
	c.close()
	t.stop()!
}

fn test_a_head_of_a_file_has_no_body() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('HEAD /file HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(true)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.head.contains('Content-Length: 11'), served.head
	c.close()
	t.stop()!
}

fn test_a_missing_file_is_a_500() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /nofile HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 500 Internal Server Error', served.head
	c.close()
	t.stop()!
}

fn test_a_handler_selected_file_range_is_the_representation() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file-range HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.head.contains('Content-Length: 5'), served.head
	assert served.head.contains('Accept-Ranges: bytes'), served.head
	assert served.body == 'world', served.body
	// The request range is resolved against the selected slice, not the whole file.
	c.write('GET /file-range HTTP/1.1\r\nHost: a\r\nRange: bytes=1-3\r\n\r\n')!
	partial := c.response(false)!
	assert partial.status() == 'HTTP/1.1 206 Partial Content', partial.head
	assert partial.head.contains('Content-Range: bytes 1-3/5'), partial.head
	assert partial.head.contains('Accept-Ranges: bytes'), partial.head
	assert partial.body == 'orl', partial.body
	// An open-ended handler range runs to the end of the file.
	c.write('GET /file-open HTTP/1.1\r\nHost: a\r\n\r\n')!
	open_range := c.response(false)!
	assert open_range.status() == 'HTTP/1.1 200 OK', open_range.head
	assert open_range.head.contains('Content-Length: 5'), open_range.head
	assert open_range.body == 'world', open_range.body
	c.close()
	t.stop()!
}

fn test_a_handler_selected_206_gets_its_content_range() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file-206 HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 206 Partial Content', served.head
	assert served.head.contains('Content-Range: bytes 6-10/11'), served.head
	assert served.head.contains('Content-Length: 5'), served.head
	assert served.body == 'world', served.body
	c.close()
	t.stop()!
}

fn test_a_handler_range_head_and_if_range() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('HEAD /file-range HTTP/1.1\r\nHost: a\r\nRange: bytes=1-3\r\n\r\n')!
	head := c.response(true)!
	assert head.status() == 'HTTP/1.1 206 Partial Content', head.head
	assert head.head.contains('Content-Range: bytes 1-3/5'), head.head
	assert head.head.contains('Content-Length: 3'), head.head
	c.close()

	mut c2 := open(t.server.bound_addr())!
	c2.write('GET /file-range HTTP/1.1\r\nHost: a\r\nRange: bytes=1-3\r\nIf-Range: "v1"\r\n\r\n')!
	stale := c2.response(false)!
	assert stale.status() == 'HTTP/1.1 200 OK', stale.head
	assert stale.body == 'world', stale.body
	c2.close()
	t.stop()!
}

fn test_empty_and_invalid_file_ranges() {
	write_test_file()!
	os.write_file(test_empty_file_path, '')!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!

	mut c := open(t.server.bound_addr())!
	c.write('GET /file-empty-slice HTTP/1.1\r\nHost: a\r\n\r\n')!
	empty_slice := c.response(true)!
	assert empty_slice.status() == 'HTTP/1.1 200 OK', empty_slice.head
	assert empty_slice.head.contains('Content-Length: 0'), empty_slice.head
	c.close()

	mut c2 := open(t.server.bound_addr())!
	c2.write('GET /file-empty HTTP/1.1\r\nHost: a\r\nRange: bytes=garbage\r\n\r\n')!
	empty_file := c2.response(true)!
	assert empty_file.status() == 'HTTP/1.1 200 OK', empty_file.head
	assert empty_file.head.contains('Content-Length: 0'), empty_file.head
	assert empty_file.head.contains('Accept-Ranges: bytes'), empty_file.head
	c2.close()

	for route in ['/file-negative', '/file-past-end', '/file-206-empty'] {
		mut bad := open(t.server.bound_addr())!
		bad.write('GET ${route} HTTP/1.1\r\nHost: a\r\n\r\n')!
		served := bad.response(false)!
		assert served.status() == 'HTTP/1.1 500 Internal Server Error', '${route}: ${served.head}'
		bad.close()
	}
	t.stop()!
}

fn test_a_handler_chosen_416_keeps_its_file_body() {
	write_test_file()!
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /file-416 HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 416 Range Not Satisfiable', served.head
	assert served.head.contains('Content-Length: 11'), served.head
	assert served.head.contains('Content-Type:'), served.head
	assert served.body == 'hello world', served.body
	c.close()
	t.stop()!
}

fn test_a_stream_body_is_chunked() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /stream HTTP/1.1\r\nHost: a\r\n\r\n')!
	raw := c.read_to_end()
	assert raw.contains('Transfer-Encoding: chunked'), raw
	assert raw.contains('\r\n\r\n3\r\none\r\n3\r\ntwo\r\n5\r\nthree\r\n0\r\n\r\n'), raw
	time.sleep(10 * time.millisecond)
	assert t.server.inner.test_worker_conns(0).len == 0, 'a closed stream connection was not recycled'
	c.close()
	t.stop()!
}

fn test_a_head_stream_does_not_leave_the_request_in_the_buffer() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('HEAD /head-stream HTTP/1.1\r\nHost: a\r\n\r\nGET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	head := c.response(true)!
	assert head.status() == 'HTTP/1.1 200 OK', head.head
	assert !head.head.contains('Transfer-Encoding'), head.head
	assert !head.head.contains('Content-Length'), head.head
	ok_hello(c.response(false)!)!
	c.close()
	t.stop()!
}

fn test_a_taken_connection_is_written_by_the_handler() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /take HTTP/1.1\r\nHost: a\r\n\r\n')!
	// The transport writes no response of its own: every byte here is the handler's.
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'raw!', served.body
	assert c.eof(), 'a takeover closes the connection when the handler returns'
	time.sleep(10 * time.millisecond)
	assert t.server.inner.test_worker_conns(0).len == 0, 'a taken connection stayed in the loop'
	c.close()
	t.stop()!
}

fn test_a_detached_connection_stays_open() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1)!
	mut c := open(t.server.bound_addr())!
	c.conn.set_read_timeout(200 * time.millisecond)
	c.write('GET /detach HTTP/1.1\r\nHost: a\r\n\r\n')!
	served := c.response(false)!
	assert served.body == 'bye', served.body
	// A detach leaves the descriptor to whoever the handler gave it to, so the
	// transport neither writes nor closes it: the client sees a connection that
	// stays open instead of an end of stream.
	assert !c.eof(), 'a detached connection was closed by the transport'
	time.sleep(10 * time.millisecond)
	assert t.server.inner.test_worker_conns(0).len == 0, 'a detached connection stayed in the loop'
	c.close()
	t.stop()!
}

fn test_a_soak_reuses_the_buffers_of_finished_connections() {
	app := socket_app()!
	per_conn := 157
	waves := 4
	conns := 16
	t := start_server(app, vix.Limits{}.resolved(), 1, max_conns: conns * 4)!
	for _ in 0 .. waves {
		mut clients := []Client{cap: conns}
		for _ in 0 .. conns {
			mut c := open(t.server.bound_addr())!
			c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n'.repeat(per_conn))!
			clients << c
		}
		for mut c in clients {
			for _ in 0 .. per_conn {
				ok_hello(c.response(false)!)!
			}
			c.close()
		}
		// The connections of this wave are finished before the next one starts, so
		// their buffers are what the next wave reuses.
		time.sleep(20 * time.millisecond)
	}
	assert t.server.live() == 0, 'a connection survived the soak'
	// Every connection of the first wave allocated one object; the later waves
	// reused them instead of allocating again.
	made := t.server.inner.test_worker_made(0)
	assert made <= conns, 'the soak allocated ${made} connection objects for ${conns} at a time'
	t.stop()!
}

// test_an_idle_connection_releases_its_buffers pins the lending contract: once a
// keep-alive request is answered and the peer is idle, the connection holds no
// read, output or scratch buffer; the lane pool owns them.
fn test_an_idle_connection_releases_its_buffers() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1, max_conns: 8)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(c.response(false)!)!
	time.sleep(10 * time.millisecond)
	conns := t.server.inner.test_worker_conns(0)
	assert conns.len == 1
	for snap in conns {
		assert !snap.read_held, 'an idle connection still holds a read buffer'
		assert !snap.out_held, 'an idle connection still holds an output buffer'
		assert snap.read_len == 0 && snap.out_len == 0
		assert snap.filled == 0 && snap.sent == 0
		conn := unsafe { &Conn(snap.proto_ptr) }
		assert conn.ctx.resp.headers.len == 0 && conn.ctx.resp.body_buf.len == 0
		body := conn.ctx.resp.body
		if body is vix.Text {
			assert body.value == '', 'an idle connection retained the previous body'
		} else {
			assert false, 'clear_after_response must reset the body to Text'
		}
	}
	c.close()
	t.stop()!
}

// test_a_partial_request_keeps_its_read_buffer_until_complete checks that a
// connection mid-request keeps the read lease, then returns it once the request
// is answered and the connection is idle again.
fn test_a_partial_request_keeps_its_read_buffer_until_complete() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 1, max_conns: 8)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /hello HTTP/1.1\r\nHost: a')!
	time.sleep(10 * time.millisecond)
	conns := t.server.inner.test_worker_conns(0)
	assert conns.len == 1
	for snap in conns {
		assert snap.read_held, 'a partial request dropped its read buffer'
		assert snap.filled > 0
	}
	c.write('\r\n\r\n')!
	ok_hello(c.response(false)!)!
	time.sleep(10 * time.millisecond)
	for snap in t.server.inner.test_worker_conns(0) {
		assert !snap.read_held && !snap.out_held
		assert snap.filled == 0 && snap.sent == 0
	}
	c.close()
	t.stop()!
}

fn test_shutdown_before_run_returns() {
	addr := free_addr()!
	mut transport := new(listen: socket_server.listen_for_test(addr), max_conns: 8)
	transport.shutdown(time.second)!
	app := vix.new(&SocketApp{})
	opts := vix.Options{
		shutdown_timeout: 200 * time.millisecond
		limits:           vix.Limits{}.resolved()
	}
	mut done := chan bool{}
	spawn fn [transport, app, opts, done] () {
		mut t := transport
		t.run(app, opts) or {}
		done <- true
	}()
	mut returned := false
	select {
		_ := <-done {
			returned = true
		}
		500 * time.millisecond {
		}
	}
	assert returned, 'http1 run did not return after shutdown before run'
}

// test_shutdown_timeout_is_an_error_and_a_second_call_waits_for_quiescence pins
// the adapter contract: an expired deadline reports an error instead of claiming
// the request drained, and once the handler returns a later shutdown succeeds.
fn test_shutdown_timeout_is_an_error_and_a_second_call_waits_for_quiescence() {
	entered := chan bool{}
	release := chan bool{cap: 1}
	defer {
		_ := release.try_push(true)
	}
	app := gated_app(entered, release)!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /gate HTTP/1.1\r\nHost: a\r\n\r\n')!
	_ := <-entered
	mut timed_out := false
	t.server.shutdown(20 * time.millisecond) or {
		timed_out = err.msg().contains('timed out')
	}
	assert timed_out, 'a live request at the deadline must return a timeout error'
	release <- true
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'slow', served.body
	c.close()
	t.server.shutdown(2 * time.second)!
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&t.flag.set) != 0 {
			return
		}
		time.sleep(time.millisecond)
	}
	assert false, 'run did not return after the second shutdown'
}

// test_concurrent_shutdowns_wait_for_the_same_quiescence proves a second caller
// joins the same drain instead of returning success while the handler is live.
fn test_concurrent_shutdowns_wait_for_the_same_quiescence() {
	entered := chan bool{}
	release := chan bool{cap: 1}
	defer {
		_ := release.try_push(true)
	}
	app := gated_app(entered, release)!
	t := start_server(app, vix.Limits{}.resolved(), 0)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /gate HTTP/1.1\r\nHost: a\r\n\r\n')!
	_ := <-entered
	mut results := chan string{cap: 2}
	spawn fn [t, results] () {
		mut message := ''
		t.server.shutdown(time.second) or { message = err.msg() }
		results <- message
	}()
	spawn fn [t, results] () {
		mut message := ''
		t.server.shutdown(time.second) or { message = err.msg() }
		results <- message
	}()
	time.sleep(20 * time.millisecond)
	release <- true
	first := <-results
	second := <-results
	assert first == '', 'first shutdown failed: ${first}'
	assert second == '', 'second shutdown failed: ${second}'
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'slow', served.body
	c.close()
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&t.flag.set) != 0 {
			return
		}
		time.sleep(time.millisecond)
	}
	assert false, 'run did not return after concurrent shutdowns'
}

fn test_the_accept_loop_serves_two_clients_and_stops() {
	app := socket_app()!
	t := start_server(app, vix.Limits{}.resolved(), 0, max_conns: 8)!
	mut first := open(t.server.bound_addr())!
	mut second := open(t.server.bound_addr())!
	first.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	second.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n')!
	ok_hello(first.response(false)!)!
	ok_hello(second.response(false)!)!
	// Both connections are idle, so a shutdown closes them and returns at once.
	t.stop()!
	assert t.server.live() == 0, 'a connection survived the shutdown'
	assert first.eof(), 'the first connection survived the shutdown'
	assert second.eof(), 'the second connection survived the shutdown'
	first.close()
	second.close()
}

fn test_a_request_in_flight_finishes_before_the_shutdown_returns() {
	entered := chan bool{}
	release := chan bool{cap: 1}
	defer {
		_ := release.try_push(true)
	}
	app := gated_app(entered, release)!
	t := start_server(app, vix.Limits{}.resolved(), 0, max_conns: 8)!
	mut c := open(t.server.bound_addr())!
	c.write('GET /gate HTTP/1.1\r\nHost: a\r\n\r\n')!
	_ := <-entered
	// The handler is blocked, so the request is in flight when shutdown starts.
	mut stopped := chan string{}
	spawn fn [t, stopped] () {
		mut message := ''
		t.stop() or { message = err.msg() }
		stopped <- message
	}()
	for _ in 0 .. 500 {
		if t.server.inner.test_stopping() != 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert t.server.inner.test_stopping() != 0, 'shutdown did not start'
	release <- true
	served := c.response(false)!
	assert served.status() == 'HTTP/1.1 200 OK', served.head
	assert served.body == 'slow', served.body
	message := <-stopped
	assert message == '', message
	assert t.server.live() == 0, 'a connection survived the shutdown'
	c.close()
}
