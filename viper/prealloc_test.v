// vtest vflags: -prealloc
module viper

import io
import net
import os
import strconv
import time
import vix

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
		r.get('/file', fn (mut c vix.Ctx) ! {
			// `all_before` and the concatenation both allocate, so the path is an
			// arena string and not the constant the compiler folded.
			c.resp.body = vix.File{
				path: arena_file.all_before('.txt') + '.txt'
			}
		})!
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
fn start_prealloc_server() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		mut app := pre_app()!
		addr := free_addr()!
		app.listen(addr)
		mut done := chan string{}
		spawn serve_prealloc(mut app, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

fn serve_prealloc(mut app vix.App, done chan string) {
	mut message := ''
	serve(mut app) or { message = err.msg() }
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
	app, addr, done := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	for _ in 0 .. 1_000 {
		check(mut conn, '/alloc/1', 'body-1', 'yes')!
	}
	start_rss := rss_kb()
	if start_rss < 0 {
		eprintln('skipping: this platform cannot report the resident set size')
		conn.close()!
		app.stop()!
		_ := <-done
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
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := end - mid
	// 4 MB over 5 000 requests catches a leak of 800 bytes per request while
	// leaving room for the allocator to settle.
	assert grown < 4 * 1024, 'RSS grew by ${grown} KB in the second 5 000 requests (first batch ${mid - start_rss} KB)'
}

// test_a_body_over_the_write_buffer_survives_the_scope serves a body larger than
// the connection's write buffer twice on one connection. The buffer outlives the
// request, so it must grow on the normal heap and not inside the scope that is
// freed right after the write: a buffer grown in the arena would leave the second
// response in memory the arena already reclaimed.
fn test_a_body_over_the_write_buffer_survives_the_scope() {
	app, addr, done := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	want := big_body()
	check(mut conn, '/big', want, '')!
	check(mut conn, '/big', want, '')!
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_stream_producer_runs_in_the_arena exercises the one path where the scope
// stays current: the producer's chunk allocations must be freed with the request,
// and the response must still reach the client whole.
fn test_a_stream_producer_runs_in_the_arena() {
	app, addr, done := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	scope := unsafe { prealloc_scope_begin() }
	conn.write_string('GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_to_eof(mut conn)!
	ok := response.starts_with('HTTP/1.1 200 OK\r\n') && response.contains('data: event-3\n\n')
		&& response.ends_with('0\r\n\r\n')
	unsafe { prealloc_scope_end(scope) }
	conn.close()!
	app.stop()!
	message := <-done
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
	app, addr, done := start_prealloc_server()!
	mut conn := net.dial_tcp(addr)!
	check(mut conn, '/file', payload, '')!
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}
