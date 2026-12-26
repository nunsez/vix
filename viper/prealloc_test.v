// vtest vflags: -prealloc -d prealloc_stats
module viper

import io
import net
import os
import strconv
import time
import vix
import vix.plugin.ws

// The `-prealloc` half of the transport's memory contract: every request runs in
// its own `prealloc_scope` arena, so request-scoped allocation is a bump pointer
// that is freed when the response has been written. This file is compiled only
// with `-prealloc`; the default build has no arena to test.
//
// Unlike the `fasthttp` adapter, viper opens the scope itself: it owns the loop and
// borrows no backend, so the arena is the transport's own. The helpers are repeated
// here on purpose — V compiles every `_test.v` file as its own program, so a helper
// defined in `serve_test.v` is not visible in this one.

// PreApp is the application struct of this file.
@[heap]
struct PreApp {}

// arena_file is the file the `/file` route serves. The handler builds the path by
// concatenation, so the string it hands to the transport lives in the request arena
// and must be copied before the scope is freed.
const arena_file = '/tmp/viper_prealloc_test_file.txt'

// big_body is larger than the transport's 16 KiB write buffer, so the connection
// buffer has to grow while the response is serialized. It is built on demand, so
// the handler allocates it inside the request scope.
fn big_body() string {
	return 'x'.repeat(64 * 1024)
}

fn pre_app() !&vix.App {
	app := vix.new(&PreApp{})
	_ := app.hub()!
	app.routes(fn (mut r vix.Router) ! {
		r.get('/alloc/{n}', fn (mut c vix.Ctx) ! {
			// The header block and the body are built inside the request arena: the
			// header array grows there and the body is a fresh string, so both would
			// be dead after the scope is freed.
			c.resp.append_header_custom('X-Alloc', 'yes')!
			c.resp.text('body-' + c.req.param('n'))
		})!
		r.get('/big', fn (mut c vix.Ctx) ! {
			c.resp.text(big_body())
		})!
		r.get('/events', fn (mut c vix.Ctx) ! {
			c.resp.sse(fn (mut w io.Writer) ! {
				for i in 1 .. 4 {
					w.write('data: event-${i}\n\n'.bytes())!
				}
			})!
		})!
		r.get('/take', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'.bytes())!
			conn.close()!
		})!
		r.get('/file', fn (mut c vix.Ctx) ! {
			// `all_before` and the concatenation both allocate, so the path is an
			// arena string and not the constant the compiler folded.
			c.resp.body = vix.File{
				path: arena_file.all_before('.txt') + '.txt'
			}
		})!
		r.get('/ws', ws.new(
			on_message: fn (mut w ws.Ws, msg ws.WsMessage) {
				if msg.text {
					w.write_text_bytes(msg.data) or {}
				} else {
					w.write_binary(msg.data) or {}
				}
			}
		))!
	})!
	return app
}

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

// start_prealloc_server binds a server to a free port and waits until it answers. A port taken
// between `free_addr` and the bind makes `run` return an error; that attempt is
// retried with a fresh app.
fn start_prealloc_server() !(&vix.App, string, chan string, thread) {
	app, _, addr, done, worker := start_prealloc_server_with_transport()!
	return app, addr, done, worker
}

// stop_prealloc_server stops the server, waits for its message and joins the
// thread. Joining matters under -prealloc: the sender is still inside the channel
// push when the receiver wakes, and the test main thread must not exit and free
// the arena while the server thread still uses the channel.
fn stop_prealloc_server(app &vix.App, done chan string, worker thread) !string {
	mut a := unsafe { &vix.App(app) }
	a.stop()!
	message := <-done
	worker.wait()
	return message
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

fn content_length(head string) int {
	for line in head.split('\r\n') {
		lower := line.to_lower()
		if lower.starts_with('content-length:') {
			value := lower.all_after(':').trim_space()
			return strconv.parse_int(value, 10, 32) or { 0 }
		}
	}
	return 0
}

// read_response reads one response, body included, from a keep-alive connection.
fn read_response(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	mut total := -1
	for {
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed before the response was complete')
		}
		acc << buf[..n]
		text := acc.bytestr()
		if total < 0 {
			head_end := text.index('\r\n\r\n') or { -1 }
			if head_end >= 0 {
				total = head_end + 4 + content_length(text[..head_end])
			}
		}
		if total >= 0 && acc.len >= total {
			return text
		}
	}
}

// read_to_eof reads until the peer closes, which is what a stream with
// `Connection: close` does after the terminator.
fn read_to_eof(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		acc << buf[..n]
	}
	return acc.bytestr()
}

// rss_kb returns the resident set size of this process in kilobytes, or -1 when
// the platform cannot report it.
fn rss_kb() i64 {
	$if windows {
		return -1
	} $else {
		res := os.exec(['ps', '-o', 'rss=', '-p', os.getpid().str()])
		if res.exit_code != 0 {
			return -1
		}
		return strconv.parse_int(res.output.trim_space(), 10, 64) or { -1 }
	}
}

// response_header returns the value of `name` in a raw response head, or `''`.
fn response_header(response string, name string) string {
	head := response.all_before('\r\n\r\n')
	for line in head.split('\r\n') {
		if line.len > name.len && line[..name.len].to_lower() == name.to_lower()
			&& line[name.len] == `:` {
			return line[name.len + 1..].trim_space()
		}
	}
	return ''
}

// check sends one keep-alive request and verifies the answer. The exchange runs in
// its own scope, so the client's strings are freed before the next request and the
// resident set the RSS test measures belongs to the server, not to the driver.
fn check(mut conn net.TcpConn, path string, want_body string, want_header string) ! {
	scope := unsafe { prealloc_scope_begin() }
	conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_response(mut conn)!
	status_ok := response.starts_with('HTTP/1.1 200 OK\r\n')
	body_ok := response.ends_with('\r\n\r\n${want_body}')
	header := response_header(response, 'X-Alloc')
	head := response.all_before('\r\n\r\n')
	unsafe { prealloc_scope_end(scope) }
	if !status_ok {
		return error('${path}: expected a 200, got "${head}"')
	}
	if !body_ok {
		return error('${path}: expected a body of ${want_body.len} bytes, got ${response.len - head.len - 4}')
	}
	if header != want_header {
		return error('${path}: expected X-Alloc "${want_header}", got "${header}"')
	}
}

// test_ten_thousand_requests_do_not_grow_rss serves 10 000 requests over one
// keep-alive connection and asserts the second equal batch does not grow the
// process. The route grows the header block and allocates a body inside the
// request scope, so a scope that is not freed, or a reused context that still
// points into a freed one, shows up here.
fn test_ten_thousand_requests_do_not_grow_rss() {
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	for _ in 0 .. 1_000 {
		check(mut conn, '/alloc/1', 'body-1', 'yes')!
	}
	start_rss := rss_kb()
	if start_rss < 0 {
		eprintln('skipping: this platform cannot report the resident set size')
		conn.close()!
		_ := stop_prealloc_server(app, done, worker)!
		return
	}
	for _ in 0 .. 5_000 {
		check(mut conn, '/alloc/1', 'body-1', 'yes')!
	}
	mid := rss_kb()
	for _ in 0 .. 5_000 {
		check(mut conn, '/alloc/1', 'body-1', 'yes')!
	}
	end := rss_kb()
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := end - mid
	// 4 MB over 5 000 requests catches a leak of 800 bytes per request while
	// leaving room for the allocator to settle.
	assert grown < 4 * 1024, 'RSS grew by ${grown} KB in the second 5 000 requests (first batch ${mid - start_rss} KB)'
}

// test_a_takeover_that_closes_its_connection_releases_it_once covers the path
// where the handler closes the connection through the view it took over: the
// transport must not close or free the `net` object a second time on return.
fn test_a_takeover_that_closes_its_connection_releases_it_once() {
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	conn.write_string('GET /take HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_response(mut conn)!
	assert response.ends_with('\r\n\r\nok'), 'expected the takeover response, got "${response}"'
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_connection_churn_does_not_grow_the_arena opens and closes connections
// without a request, so the accept, attach and recycle paths are exercised. The
// accepted connection and its peer address are heap-owned and freed on recycle;
// the arena counters catch a per-connection leak that the RSS bound misses.
// Each churn waits for the server to close its side and recycle the connection
// before the next one, so the arena cannot grow from the worker's connection
// pool reaching a higher high-water mark under an accept backlog.
fn test_connection_churn_does_not_grow_the_arena() {
	app, srv, addr, done, worker := start_prealloc_server_with_transport()!
	for _ in 0 .. 100 {
		churn_once(addr, srv)!
	}
	before := prealloc_stats_snapshot()
	assert before.enabled, 'the test needs -d prealloc_stats'
	for _ in 0 .. 2_000 {
		churn_once(addr, srv)!
	}
	after := prealloc_stats_snapshot()
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := i64(after.used_bytes) - i64(before.used_bytes)
	assert grown < 64 * 1024, 'connection churn grew the arena by ${grown} bytes'
}

// start_prealloc_server_with_transport is start_prealloc_server for a test that
// also needs the transport to observe its connection count.
fn start_prealloc_server_with_transport() !(&vix.App, &Server, string, chan string, thread) {
	for _ in 0 .. 5 {
		mut app := pre_app()!
		addr := free_addr()!
		mut done := chan string{}
		srv := &Server{
			opts: Options{
				addr:      addr
				max_conns: 1024
			}.resolved()
		}
		worker := spawn serve_prealloc_with_transport(mut app, srv, done)
		if wait_listening(addr, done)! {
			return app, srv, addr, done, worker
		}
	}
	return error('could not bind a free port after 5 attempts')
}

fn serve_prealloc_with_transport(mut app vix.App, srv &Server, done chan string) {
	mut message := ''
	app.run(srv) or { message = err.msg() }
	done <- message
}

fn churn_once(addr string, srv &Server) ! {
	scope := unsafe { prealloc_scope_begin() }
	defer {
		unsafe { prealloc_scope_end(scope) }
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	net.shutdown(conn.sock.handle, how: .write)
	mut buf := []u8{len: 1}
	for {
		n := conn.read(mut buf) or {
			if err is io.Eof {
				break
			}
			return err
		}
		if n == 0 {
			break
		}
	}
	conn.close()!
	for _ in 0 .. 2_000 {
		if srv.live() == 0 {
			return
		}
		time.sleep(100 * time.microsecond)
	}
	return error('the transport did not release the churned connection')
}

// test_a_body_over_the_write_buffer_survives_the_scope serves a body larger than
// the connection's write buffer twice on one connection. The buffer outlives the
// request, so it must grow on the normal heap and not inside the scope that is
// freed right after the write: a buffer grown in the arena would leave the second
// response in memory the arena already reclaimed.
fn test_a_body_over_the_write_buffer_survives_the_scope() {
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	want := big_body()
	check(mut conn, '/big', want, '')!
	check(mut conn, '/big', want, '')!
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_stream_producer_runs_in_the_arena exercises the one path where the scope
// stays current: the producer's chunk allocations must be freed with the request,
// and the response must still reach the client whole.
fn test_a_stream_producer_runs_in_the_arena() {
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	scope := unsafe { prealloc_scope_begin() }
	conn.write_string('GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_to_eof(mut conn)!
	ok := response.starts_with('HTTP/1.1 200 OK\r\n') && response.contains('data: event-3\n\n')
		&& response.ends_with('0\r\n\r\n')
	unsafe { prealloc_scope_end(scope) }
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
	assert ok, 'expected three SSE events and a terminator'
}

// test_an_arena_file_path_is_copied_before_the_scope_is_freed serves a file whose
// path the handler built inside the request scope: the transport opens the file
// after the handler returned, so the path must be copied out of the arena and the
// bytes must reach the client whole.
fn test_an_arena_file_path_is_copied_before_the_scope_is_freed() {
	payload := 'prealloc-file-body'
	os.write_file(arena_file, payload)!
	defer {
		os.rm(arena_file) or {}
	}
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	check(mut conn, '/file', payload, '')!
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_shutdown_timeout_keeps_a_live_request_arena_valid proves the timeout path
// leaves the live request's arena intact until the handler finishes, and a second
// shutdown then observes quiescence instead of freeing memory under the handler.
fn test_shutdown_timeout_keeps_a_live_request_arena_valid() {
	addr := free_addr()!
	mut srv := &Server{
		opts: Options{
			addr: addr
		}.resolved()
	}
	entered := chan bool{}
	release := chan bool{cap: 1}
	defer {
		_ := release.try_push(true)
	}
	app := vix.new(&PreApp{})
	app.routes(fn [entered, release] (mut r vix.Router) ! {
		r.get('/slow', fn [entered, release] (mut c vix.Ctx) ! {
			entered <- true
			_ := <-release
			c.resp.text('slow')
		})!
	})!
	opts := vix.Options{
		addr:             addr
		shutdown_timeout: 20 * time.millisecond
		workers:          1
		limits:           vix.Limits{}.resolved()
	}
	mut done := chan string{}
	worker := spawn fn [srv, app, opts, done] () {
		mut message := ''
		srv.run(app, opts) or { message = err.msg() }
		done <- message
	}()
	for _ in 0 .. 500 {
		if srv.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	_ := <-entered
	mut timed_out := false
	srv.shutdown(20 * time.millisecond) or { timed_out = err.msg().contains('timed out') }
	assert timed_out, 'a live request at the deadline must return a timeout error'
	release <- true
	response := read_response(mut conn)!
	assert response.starts_with('HTTP/1.1 200 OK\r\n'), response.all_before('\r\n\r\n')
	assert response.ends_with('\r\n\r\nslow'), response
	conn.close()!
	srv.shutdown(2 * time.second)!
	message := <-done
	worker.wait()
	assert message == '', 'expected a clean run exit, got ${message}'
}

// read_ws_head reads a WebSocket handshake response up to its blank line.
fn read_ws_head(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 1}
	for {
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed before the WebSocket head')
		}
		acc << buf[..n]
		if acc.len >= 4 && acc[acc.len - 4..].bytestr() == '\r\n\r\n' {
			return acc.bytestr()
		}
	}
}

// ws_masked_frame builds one masked client frame with the shortest length form.
fn ws_masked_frame(opcode u8, payload []u8, fin bool) []u8 {
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	mut out := []u8{cap: payload.len + 14}
	out << (if fin { u8(0x80) } else { u8(0) }) | opcode
	if payload.len < 126 {
		out << (0x80 | u8(payload.len))
	} else if payload.len <= 65535 {
		out << (0x80 | 126)
		out << u8(payload.len >> 8)
		out << u8(payload.len & 0xff)
	} else {
		out << (0x80 | 127)
		for i := 7; i >= 0; i-- {
			out << u8((u64(payload.len) >> (u64(i) * 8)) & 0xff)
		}
	}
	out << mask
	for i, b in payload {
		out << b ^ mask[i & 3]
	}
	return out
}

// ws_read_echo reads one unmasked text echo frame and checks its payload.
fn ws_read_echo(mut conn net.TcpConn, payload []u8) ! {
	mut head := []u8{len: 2}
	io.read_full(mut conn, mut head)!
	if head[0] != 0x81 {
		return error('unexpected echo opcode ${head[0]:x}')
	}
	mut length := u64(head[1] & 0x7f)
	if length == 126 {
		mut ext := []u8{len: 2}
		io.read_full(mut conn, mut ext)!
		length = (u64(ext[0]) << 8) | ext[1]
	} else if length == 127 {
		mut ext := []u8{len: 8}
		io.read_full(mut conn, mut ext)!
		length = 0
		for b in ext {
			length = (length << 8) | b
		}
	}
	if int(length) != payload.len {
		return error('expected ${payload.len} bytes, got ${length}')
	}
	mut body := []u8{len: payload.len}
	io.read_full(mut conn, mut body)!
	for i, b in payload {
		if body[i] != b {
			return error('echo payload differs at byte ${i}')
		}
	}
}

// ws_echo_batches sends `batches` batches of 16 frames and verifies every echo.
// Each batch runs in its own scope so the client's allocations are freed and do
// not appear in the resident set of the server in the same process.
fn ws_echo_batches(mut conn net.TcpConn, batch []u8, mut head []u8, mut payload []u8, batches int) ! {
	for _ in 0 .. batches {
		scope := unsafe { prealloc_scope_begin() }
		conn.write(batch)!
		for _ in 0 .. 16 {
			io.read_full(mut conn, mut head)!
			if head[0] != 0x81 || head[1] != u8(payload.len) {
				unsafe { prealloc_scope_end(scope) }
				return error('unexpected echo frame head ${head[0]:x} ${head[1]:x}')
			}
			io.read_full(mut conn, mut payload)!
			if payload[0] != `x` || payload[payload.len - 1] != `x` {
				unsafe { prealloc_scope_end(scope) }
				return error('the echo payload was corrupted')
			}
		}
		unsafe { prealloc_scope_end(scope) }
	}
}

// test_echo_frames_do_not_grow_rss sends many WebSocket echo frames over one
// connection and asserts the second equal batch does not grow the process. The
// hub loop owns the frame and output buffers outside any request arena, so a
// per-frame allocation there is a leak under `-prealloc`; this test catches it.
fn test_echo_frames_do_not_grow_rss() {
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	head := read_ws_head(mut conn)!
	if !head.starts_with('HTTP/1.1 101 Switching Protocols') {
		conn.close()!
		_ := stop_prealloc_server(app, done, worker)!
		assert false, 'expected 101, got "${head}"'
	}
	payload := []u8{len: 64, init: `x`}
	frame := ws_masked_frame(1, payload, true)
	mut batch := []u8{cap: frame.len * 16}
	for _ in 0 .. 16 {
		batch << frame
	}
	mut resp_head := []u8{len: 2}
	mut resp_payload := []u8{len: payload.len}
	ws_echo_batches(mut conn, batch, mut resp_head, mut resp_payload, 100)!
	start_rss := rss_kb()
	if start_rss < 0 {
		eprintln('skipping: this platform cannot report the resident set size')
		conn.close()!
		_ := stop_prealloc_server(app, done, worker)!
		return
	}
	ws_echo_batches(mut conn, batch, mut resp_head, mut resp_payload, 1000)!
	mid := rss_kb()
	ws_echo_batches(mut conn, batch, mut resp_head, mut resp_payload, 1000)!
	end := rss_kb()
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := end - mid
	// 16 000 frames per half; the old per-frame leak of ~700 B grew the process
	// by several megabytes in the second half, while the fixed path stays flat.
	assert grown < 4 * 1024, 'RSS grew by ${grown} KB in the second 16 000 echo frames (first batch ${mid - start_rss} KB)'
}

// test_large_echo_frames_grow_the_heap_buffers sends a frame larger than both
// initial connection buffers and then a fragmented message larger than the
// decoder's initial fragment buffer. Every buffer must survive the growth and
// the echo must come back whole.
fn test_large_echo_frames_grow_the_heap_buffers() {
	app, addr, done, worker := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	head := read_ws_head(mut conn)!
	if !head.starts_with('HTTP/1.1 101 Switching Protocols') {
		conn.close()!
		_ := stop_prealloc_server(app, done, worker)!
		assert false, 'expected 101, got "${head}"'
	}
	payload := []u8{len: 12 * 1024, init: `z`}
	conn.write(ws_masked_frame(1, payload, true))!
	ws_read_echo(mut conn, payload)!
	left := payload[..payload.len / 2]
	right := payload[payload.len / 2..]
	conn.write(ws_masked_frame(1, left, false))!
	conn.write(ws_masked_frame(0, right, true))!
	ws_read_echo(mut conn, payload)!
	conn.close()!
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_ws_connection_churn_keeps_rss_flat opens, uses and closes WebSocket
// connections repeatedly. The server side allocates the connection view, the
// attach queue item and the Ws object per connection; all of them must be
// released or collected, or a server that accepts new clients grows forever.
fn test_ws_connection_churn_keeps_rss_flat() {
	app, addr, done, worker := start_prealloc_server()!
	payload := []u8{len: 256, init: `x`}
	frame := ws_masked_frame(1, payload, true)
	handshake := 'GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
	for _ in 0 .. 20 {
		scope := unsafe { prealloc_scope_begin() }
		mut conn := net.dial_tcp(addr)!
		conn.set_read_timeout(5 * time.second)
		conn.write_string(handshake)!
		head := read_ws_head(mut conn)!
		if !head.starts_with('HTTP/1.1 101 Switching Protocols') {
			unsafe { prealloc_scope_end(scope) }
			conn.close()!
			_ := stop_prealloc_server(app, done, worker)!
			assert false, 'expected 101, got "${head}"'
		}
		conn.write(frame)!
		ws_read_echo(mut conn, payload)!
		conn.close()!
		unsafe { prealloc_scope_end(scope) }
	}
	start_rss := rss_kb()
	if start_rss < 0 {
		eprintln('skipping: this platform cannot report the resident set size')
		_ := stop_prealloc_server(app, done, worker)!
		return
	}
	for _ in 0 .. 300 {
		scope := unsafe { prealloc_scope_begin() }
		mut conn := net.dial_tcp(addr)!
		conn.set_read_timeout(5 * time.second)
		conn.write_string(handshake)!
		head := read_ws_head(mut conn)!
		if !head.starts_with('HTTP/1.1 101 Switching Protocols') {
			unsafe { prealloc_scope_end(scope) }
			conn.close()!
			_ := stop_prealloc_server(app, done, worker)!
			assert false, 'expected 101, got "${head}"'
		}
		conn.write(frame)!
		ws_read_echo(mut conn, payload)!
		conn.close()!
		unsafe { prealloc_scope_end(scope) }
	}
	end_rss := rss_kb()
	message := stop_prealloc_server(app, done, worker)!
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := end_rss - start_rss
	assert grown < 4 * 1024, 'WebSocket connection churn grew RSS by ${grown} KB'
}

// test_a_connection_object_is_allocated_on_the_heap pins the GC root: under
// prealloc a LoopConn allocated in the arena is invisible to the collector, so
// the connection view and socket it holds can be reclaimed while the worker still
// uses them. The object must live on the ordinary heap; its buffers stay in the
// arena.
fn test_a_connection_object_is_allocated_on_the_heap() {
	mut s := &Server{
		opts: Options{}.resolved()
	}
	mut w := &Worker{
		srv: s
	}
	scope := unsafe { prealloc_scope_begin() }
	c := w.new_conn()
	owned := unsafe { prealloc_scope_owns(scope, voidptr(c)) }
	unsafe { prealloc_scope_end(scope) }
	assert !owned, 'LoopConn must live on the GC heap so its connection view is traced'
}
