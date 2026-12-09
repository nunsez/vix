// vtest vflags: -prealloc
module fast

import io
import net
import os
import strconv
import time
import vix
import vix.middleware.logger
import vix.middleware.request_id

// The `-prealloc` half of the adapter's memory contract: every request runs in
// its own `prealloc_scope` arena, so request-scoped allocation is a bump pointer
// that is freed when the response has been written. This file is compiled only
// with `-prealloc`; the default build has no arena to test.
//
// The helpers are repeated here on purpose: V compiles every `_test.v` file as
// its own program, so a helper defined in `fast_test.v` is not visible in this
// one.

// PreState is the application struct of this file. The adapter tests drive the
// real dispatch, so `vix.new` needs a state pointer even when it holds nothing.
@[heap]
struct PreState {}

fn build_prealloc() !&vix.App {
	app := vix.new(&PreState{})
	// The id middleware runs on every route of this file: its id string is
	// allocated inside the request arena, which is the part of the memory
	// contract the other tests do not reach.
	app.use(request_id.new())
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ok', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.post('/body', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.get('/events', fn (mut c vix.Ctx) ! {
			c.resp.sse(fn (mut w io.Writer) ! {
				for i in 1 .. 4 {
					w.write('data: event-${i}\n\n'.bytes())!
				}
			})!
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

// start binds a server to a free port and waits until it answers. A port taken
// between `free_addr` and the bind makes `run` return an error; that attempt is
// retried with a fresh app.
fn start() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app := build_prealloc()!
		addr := free_addr()!
		app.listen(addr)
		mut done := chan string{}
		spawn serve(app, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

fn serve(app &vix.App, done chan string) {
	mut message := ''
	app.run(fast.new()) or { message = err.msg() }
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

// read_to_eof reads until the peer closes, which is what a takeover stream with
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

// exchange sends one keep-alive request and reads the response. The client-side
// allocations are freed by their own scope, so the resident set the RSS test
// measures belongs to the server, not to the test driver.
fn exchange_ok(mut conn net.TcpConn, path string) ! {
	scope := unsafe { prealloc_scope_begin() }
	conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_response(mut conn)!
	ok := response.starts_with('HTTP/1.1 200 OK\r\n')
	unsafe { prealloc_scope_end(scope) }
	if !ok {
		return error('expected a 200 for ${path}')
	}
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

// test_the_arena_owns_handler_allocations checks the primitive the request path
// relies on: a scope collects what the handler allocates, the data survives
// `leave`, and `free_after` releases it.
fn test_the_arena_owns_handler_allocations() {
	arena := arena_begin()
	assert !isnil(arena), 'expected an arena under -prealloc'
	n := 8
	s := 'vix' + n.str()
	assert unsafe { prealloc_scope_owns(arena, voidptr(s.str)) }, 'expected the string in the arena'
	arena_leave(arena)
	assert s == 'vix8', 'expected the data to survive leaving the arena'
	arena_free_after(arena)
}

// test_stable_path_copies_only_an_arena_path checks the file-path half of the
// arena rule: a path built from request data is copied into the worker's reusable
// buffer, while a literal is returned as is.
fn test_stable_path_copies_only_an_arena_path() {
	arena := arena_begin()
	n := 3
	arena_path := '/tmp/file' + n.str()
	assert unsafe { prealloc_scope_owns(arena, voidptr(arena_path.str)) }, 'expected the path in the arena'
	arena_leave(arena)
	mut buf := []u8{}
	copied := stable_path(mut buf, arena, arena_path)
	assert copied == arena_path, 'expected the same path, got "${copied}"'
	assert unsafe { !prealloc_scope_owns(arena, voidptr(copied.str)) }, 'expected a copy off the arena'
	assert unsafe { tos(buf.data, buf.len) } == arena_path, 'expected the copy in the worker buffer'
	literal := '/static/app.css'
	kept := stable_path(mut buf, arena, literal)
	assert kept == literal, 'expected a literal unchanged, got "${kept}"'
	arena_free_after(arena)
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

// test_the_request_id_survives_the_arena drives the middleware through the real
// adapter: the id is allocated inside the request scope and copied into the
// response header, so it must reach the client whole and differ per request.
fn test_the_request_id_survives_the_arena() {
	app, addr, done := start()!
	mut conn := net.dial_tcp(addr)!
	scope := unsafe { prealloc_scope_begin() }
	conn.write_string('GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	first := read_response(mut conn)!
	conn.write_string('GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	second := read_response(mut conn)!
	unsafe { prealloc_scope_end(scope) }
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
	a := response_header(first, 'X-Request-Id')
	b := response_header(second, 'X-Request-Id')
	assert a.len == 36, 'expected an id in the first response, got "${a}"'
	assert b.len == 36, 'expected an id in the second response, got "${b}"'
	assert a != b, 'expected two ids, got "${a}" twice'
}

// test_a_takeover_stream_serves_under_the_arena exercises the one path where the
// writer keeps the arena current: the producer's chunk allocations must be freed
// with the request, and the response must still reach the client whole.
fn test_a_takeover_stream_serves_under_the_arena() {
	app, addr, done := start()!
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

// test_a_chunked_body_decodes_before_the_arena proves the dechunk pass runs on the
// transport's own bytes and needs no arena: the handler sees the decoded body, and
// the request that follows it on the same connection is unaffected.
fn test_a_chunked_body_decodes_before_the_arena() {
	app, addr, done := start()!
	mut conn := net.dial_tcp(addr)!
	scope := unsafe { prealloc_scope_begin() }
	conn.write_string('POST /body HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n' +
		'4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n')!
	response := read_response(mut conn)!
	conn.write_string('POST /body HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nplain')!
	after := read_response(mut conn)!
	unsafe { prealloc_scope_end(scope) }
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
	assert response.ends_with('\r\n\r\nWikipedia'), 'expected the decoded body, got ${response}'
	assert after.ends_with('\r\n\r\nplain'), 'expected the next request intact, got ${after}'
}

// test_ten_thousand_requests_do_not_grow_rss serves 10 000 requests through one
// keep-alive connection and asserts the second equal batch does not grow the
// process: the request arena must be freed after every response.
//
// Only Linux runs it: the BSD append path hands a fresh output buffer per
// request and does not reclaim it under `-prealloc`, which is a limitation of the
// transport, not of the adapter.
fn test_ten_thousand_requests_do_not_grow_rss() {
	$if !linux {
		eprintln('skipping: the BSD append path does not reuse the write buffer under -prealloc')
		return
	}
	app, addr, done := start()!
	mut conn := net.dial_tcp(addr)!
	for _ in 0 .. 1_000 {
		exchange_ok(mut conn, '/ok')!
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
		exchange_ok(mut conn, '/ok')!
	}
	mid := rss_kb()
	for _ in 0 .. 5_000 {
		exchange_ok(mut conn, '/ok')!
	}
	last := rss_kb()
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := last - mid
	// 4 MB over 5 000 requests catches a leak of 800 bytes per request while
	// leaving room for the allocator to settle.
	assert grown < 4 * 1024, 'RSS grew by ${grown} KB in the second 5 000 requests (first batch ${mid - start_rss} KB)'
}

// build_logged is `build_prealloc` with the structured logger installed. The sink
// builds its line from string fields instead of encoding a struct: the struct
// encoder's field-info cache would be allocated inside the request arena and freed
// with it (E117), while `json2.encode` on a string does not touch it.
fn build_logged() !&vix.App {
	app := vix.new(&PreState{})
	app.use(logger.new(sink: logger.log_json))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ok', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	return app
}

// start_logged is `start` for the logged application.
fn start_logged() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app := build_logged()!
		addr := free_addr()!
		app.listen(addr)
		mut done := chan string{}
		spawn serve(app, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// test_the_log_json_survives_the_arena sends more requests than the third one,
// which is where a lazily initialized encoder cache is first read after the arena
// that created it was freed (E117). The sink runs inside the arena on every
// request, so a global allocated there would crash here.
fn test_the_log_json_survives_the_arena() {
	app, addr, done := start_logged()!
	mut conn := net.dial_tcp(addr)!
	for _ in 0 .. 5 {
		exchange_ok(mut conn, '/ok')!
	}
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'the server stopped with "${message}"'
}
