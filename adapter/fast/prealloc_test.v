// vtest vflags: -prealloc
module fast

import net
import os
import strconv
import time
import vix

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
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ok', fn (mut c vix.Ctx) !vix.Response {
			return vix.text('ok')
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
