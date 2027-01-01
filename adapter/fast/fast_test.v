module fast

import fasthttp
import io
import net
import os
import strconv
import strings
import sync.stdatomic
import time
import vix
import vix.adapter.kit
import vix.hub
import vix.internal.bytes as vbytes
import vix.internal.http as ihttp

// State is the application struct of this file. The adapter tests exercise the
// real dispatch, so the app needs a state pointer even when it holds nothing.
@[heap]
struct State {
	file_path string
	stream    &StreamProbe = unsafe { nil }
	entered   u64 // 1 once the slow handler started, read by the shutdown test
}

// StreamProbe is what the streaming routes report: how many chunks a producer
// wrote and whether it returned. Both are atomics, because the producer runs on a
// worker thread and the test reads them from its own.
@[heap]
struct StreamProbe {
	chunks  u64
	stopped u64
}

fn build(limits vix.Limits) !&vix.App {
	return build_state(limits, &State{})
}

fn build_state(limits vix.Limits, state &State) !&vix.App {
	app := vix.new(state)
	app.configure(limits: limits)
	app.routes(fn [state] (mut r vix.Router) ! {
		r.get('/probe', fn (mut c vix.Ctx) ! {
			// Nothing in this chain reads a header, so the raw block must not have
			// been split into HeaderKV. A non-zero slice means a copy happened.
			if c.req.headers.len != 0 {
				c.resp.text('copied')
			}
			c.resp.text('no-copies')
		})!
		r.get('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.header_custom('X-Probe-19'))
		})!
		r.get('/handler-date', fn (mut c vix.Ctx) ! {
			c.resp.append_header_custom('Date', 'Mon, 01 Jan 2001 00:00:00 GMT')!
			c.resp.text('dated')
		})!
		r.get('/file', fn [state] (mut c vix.Ctx) ! {
			c.resp.file(state.file_path)
		})!
		r.head('/file', fn [state] (mut c vix.Ctx) ! {
			c.resp.file(state.file_path)
		})!
		r.get('/file-range', fn [state] (mut c vix.Ctx) ! {
			c.resp.file_range(state.file_path, vix.FileRange{
				offset: 2
				length: 4
			})
		})!
		r.get('/events', fn (mut c vix.Ctx) ! {
			c.resp.sse(fn (mut w io.Writer) ! {
				for i in 1 .. 4 {
					w.write('data: event-${i}\n\n'.bytes())!
				}
			})!
		})!
		r.get('/forever', fn [state] (mut c vix.Ctx) ! {
			c.resp.stream(fn [state] (mut w io.Writer) ! {
				for _ in 0 .. 1000 {
					w.write('tick\n'.bytes()) or { break }
					stdatomic.fetch_add_u64(&state.stream.chunks, 1)
					time.sleep(5 * time.millisecond)
				}
				stdatomic.store_u64(&state.stream.stopped, 1)
			})
		})!
		r.get('/panic', fn (mut c vix.Ctx) ! {
			c.resp.stream(fn (mut w io.Writer) ! {
				w.write('data: one\n\n'.bytes())!
				panic('boom')
			})
		})!
		r.post('/body', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.post('/raw-body', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.get('/range', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.header(.range))
		})!
		r.get('/slow', fn [state] (mut c vix.Ctx) ! {
			stdatomic.store_u64(&state.entered, 1)
			time.sleep(100 * time.millisecond)
			c.resp.text('done')
		})!
		r.get('/takeover-echo', fn (mut c vix.Ctx) ! {
			mut taken := c.takeover()!
			taken.write('HTTP/1.1 101 Switching Protocols\r\n\r\n'.bytes())!
			mut buf := []u8{len: 64}
			n := taken.read(mut buf)!
			taken.write(buf[..n])!
		})!
		r.get('/takeover-loop', fn (mut c vix.Ctx) ! {
			mut taken := c.takeover()!
			taken.write('HTTP/1.1 101 Switching Protocols\r\n\r\n'.bytes())!
			mut buf := []u8{len: 64}
			for {
				n := taken.read(mut buf) or { return }
				if n == 0 {
					return
				}
				taken.write(buf[..n]) or { return }
			}
		})!
		r.get('/takeover-panic', fn (mut c vix.Ctx) ! {
			mut taken := c.takeover()!
			taken.write('HTTP/1.1 101 Switching Protocols\r\n\r\n'.bytes())!
			panic('boom')
		})!
		r.get('/detach', fn (mut c vix.Ctx) ! {
			taken := c.detach()!
			spawn late_reply(taken)
		})!
	})!
	return app
}

// late_reply writes a response through a connection whose request ended long
// before: the handler detached it and returned, so the adapter must neither close
// the connection nor reuse the wrapper the reply holds.
fn late_reply(conn vix.Conn) {
	time.sleep(50 * time.millisecond)
	mut taken := conn
	taken.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nlate'.bytes()) or { return }
	taken.close() or {}
}

// test_serving_does_not_grow_rss serves 10 000 requests through one keep-alive
// connection: a per-request allocation that is never released shows up as a
// growing resident set, which the second equal batch makes visible.
fn test_serving_does_not_grow_rss() {
	app, addr, done := start_state(vix.Limits{}, &State{})!
	mut conn := net.dial_tcp(addr)!
	for _ in 0 .. 1_000 {
		exchange(mut conn, '/probe')!
	}
	start := rss_kb()
	if start < 0 {
		eprintln('skipping: this platform cannot report the resident set size')
		conn.close()!
		app.stop()!
		_ := <-done
		return
	}
	for _ in 0 .. 5_000 {
		exchange(mut conn, '/probe')!
	}
	mid := rss_kb()
	for _ in 0 .. 5_000 {
		exchange(mut conn, '/probe')!
	}
	last := rss_kb()
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
	grown := last - mid
	// 4 MB over 5 000 requests catches a leak of 800 bytes per request while
	// leaving room for the collector settling.
	assert grown < 4 * 1024, 'RSS grew by ${grown} KB in the second 5 000 requests (first batch ${mid - start} KB)'
}

// test_responses_carry_one_transport_date proves the fasthttp adapter owns
// `Date`: every response gets one line from the worker cache, and a handler that
// sets its own Date does not produce a second one.
fn test_responses_carry_one_transport_date() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.write_string('GET /probe HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	probe_response := read_response(mut conn)!
	conn.write_string('GET /handler-date HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	dated_response := read_response(mut conn)!
	conn.close()!
	assert probe_response.count('Date:') == 1, probe_response
	assert probe_response.contains(' GMT\r\n'), probe_response
	assert dated_response.count('Date:') == 1, dated_response
	assert !dated_response.contains('2001'), dated_response
	assert dated_response.ends_with('\r\n\r\ndated'), dated_response

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_request_with_headers_copies_none is the socket half of 5.1: twenty
// request headers reach the handler, and a handler that reads none of them sees
// an unmaterialized header slice.
fn test_a_request_with_headers_copies_none() {
	app, addr, done := start(vix.Limits{})!

	mut probe := net.dial_tcp(addr)!
	probe.write_string(request_with_headers('/probe', 20))!
	probe_response := read_response(mut probe)!
	probe.close()!
	assert probe_response.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${probe_response}'
	assert probe_response.ends_with('\r\n\r\nno-copies'), 'expected an unmaterialized header slice, got ${probe_response}'

	mut echo := net.dial_tcp(addr)!
	echo.write_string(request_with_headers('/echo', 20))!
	echo_response := read_response(mut echo)!
	echo.close()!
	assert echo_response.ends_with('\r\n\r\nvalue-19'), 'expected the last header value, got ${echo_response}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_an_oversized_body_is_a_413_from_the_transport proves the body limit is the
// transport's pre-read bound: fasthttp rejects the request before the handler runs,
// so a body over `Limits.max_body_size` never reaches the chain.
fn test_an_oversized_body_is_a_413_from_the_transport() {
	app, addr, done := start(vix.Limits{
		max_body_size: 8
	})!

	mut conn := net.dial_tcp(addr)!
	conn.write_string('POST /probe HTTP/1.1\r\nHost: localhost\r\nContent-Length: 20\r\n\r\nmore than eight bytes')!
	response := read_response(mut conn)!
	conn.close()!
	assert response.starts_with('HTTP/1.1 413'), 'expected a transport 413, got ${response}'
	assert !response.contains('no-copies'), 'the handler must not run for an oversized body'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_trusted_proxy_reads_the_peer_address proves the adapter fills the peer
// address the core compares against `Options.trusted_proxy`. The lookup is a
// `getpeername` syscall, so it is made only when the list is set; the peer is the
// loopback the test dialled from, and a trusted hop that forwarded no chain is the
// client itself.
fn test_a_trusted_proxy_reads_the_peer_address() {
	app := vix.new(&State{})
	app.configure(trusted_proxy: ['127.0.0.0/8', '::1/128'])
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ip', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.client_ip() or { 'none' })
		})!
	})!
	addr := free_addr()!
	mut done := chan string{}
	spawn run_server(app, addr, done)
	if !wait_listening(addr, done)! {
		app.stop()!
		return
	}

	mut conn := net.dial_tcp(addr)!
	conn.write_string('GET /ip HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_response(mut conn)!
	conn.close()!
	at := response.index('\r\n\r\n') or { panic('no head terminator in "${response}"') }
	body := response[at + 4..]
	assert body == '127.0.0.1' || body == '::1', 'expected the loopback peer, got "${body}"'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_file_response_is_sent_with_its_length is the sendfile half of 5.3: the
// head carries the size of the file on disk and the transport streams the bytes
// after it, so a 1 MB body is never held in memory by the adapter.
fn test_a_file_response_is_sent_with_its_length() {
	path := temp_file('big.bin', 'x'.repeat(1_000_000))!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	app, addr, done := start_state(vix.Limits{}, &State{
		file_path: path
	})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /file HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_response(mut conn)!
	conn.close()!
	head_end := response.index('\r\n\r\n') or { -1 }
	assert head_end > 0, 'expected a head, got ${response[..head_end]}'
	head := response[..head_end + 2]
	assert head.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${head}'
	assert head.contains('Content-Length: 1000000\r\n'), 'expected the file length, got ${head}'
	assert head.contains('Content-Type: application/octet-stream\r\n'), 'expected a binary type, got ${head}'
	assert response.len == head_end + 4 + 1_000_000, 'expected the whole file, got ${response.len} bytes'

	// HEAD keeps the length and drops the body, so the client must not wait for
	// one: the read stops at the empty line and the connection stays usable, which
	// the second request on the same connection proves.
	mut head_conn := net.dial_tcp(addr)!
	head_conn.set_read_timeout(5 * time.second)
	head_conn.write_string('HEAD /file HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head_response := read_head(mut head_conn)!
	assert head_response.contains('Content-Length: 1000000\r\n'), 'expected the GET length, got ${head_response}'
	assert head_response.ends_with('\r\n\r\n'), 'expected no body, got ${head_response}'
	assert !head_response.contains('Connection: close'), 'expected a reusable connection, got ${head_response}'
	head_conn.write_string('GET /file HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	after_head := read_response(mut head_conn)!
	head_conn.close()!
	assert after_head.starts_with('HTTP/1.1 200 OK\r\n'), 'expected the connection to survive a HEAD, got ${after_head[..40]}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_an_sse_stream_delivers_three_events_and_closes drives a whole server-sent
// event stream over a socket: chunked framing, one chunk per event, and a closed
// connection after the terminator.
fn test_an_sse_stream_delivers_three_events_and_closes() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	raw := read_to_eof(mut conn)!
	conn.close()!
	head_end := raw.index('\r\n\r\n') or { -1 }
	assert head_end > 0, 'expected a head, got ${raw}'
	head := raw[..head_end + 2]
	assert head.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${head}'
	assert head.contains('Content-Type: text/event-stream\r\n'), 'expected the event type, got ${head}'
	assert head.contains('Cache-Control: no-cache\r\n'), 'expected no caching, got ${head}'
	assert head.contains('Transfer-Encoding: chunked\r\n'), 'expected chunked framing, got ${head}'
	assert head.contains('Connection: close\r\n'), 'expected the close, got ${head}'
	assert !head.contains('Content-Length'), 'expected no length, got ${head}'
	body := decode_chunked(raw)!
	assert body == 'data: event-1\n\ndata: event-2\n\ndata: event-3\n\n', 'expected three events, got "${body}"'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_client_disconnect_stops_the_producer proves a gone client ends the
// producer instead of leaving the worker writing into a dead socket: the write
// fails, the producer returns and the connection is released.
fn test_a_client_disconnect_stops_the_producer() {
	state := &State{
		stream: &StreamProbe{}
	}
	app, addr, done := start_state(vix.Limits{}, state)!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /forever HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${head}'
	conn.close()!

	mut stopped := false
	for _ in 0 .. 400 {
		if stdatomic.load_u64(&state.stream.stopped) != 0 {
			stopped = true
			break
		}
		time.sleep(5 * time.millisecond)
	}
	chunks := stdatomic.load_u64(&state.stream.chunks)
	assert stopped, 'expected the producer to stop after the disconnect, wrote ${chunks} chunks'
	assert chunks < 1000, 'expected the producer to stop early, wrote ${chunks} chunks'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_panic_inside_a_started_stream_closes_the_connection is G4: the status
// line is already on the wire, so a panic cannot become a 500. The adapter closes
// the connection without the terminator, and that is how the client learns the
// body is incomplete.
fn test_a_panic_inside_a_started_stream_closes_the_connection() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /panic HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	raw := read_to_eof(mut conn)!
	conn.close()!
	assert raw.contains('data: one'), 'expected the first chunk, got ${raw}'
	assert !raw.ends_with('0\r\n\r\n'), 'expected no terminator, got ${raw}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_chunked_request_body_reaches_the_handler proves the adapter removes the
// chunk framing the transport leaves in place: the handler sees the body the
// client sent, not the chunks.
fn test_a_chunked_request_body_reaches_the_handler() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('POST /body HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n' +
		'4\r\nWiki\r\n5;ext=1\r\npedia\r\n0\r\nX-Trailer: v\r\n\r\n')!
	response := read_response(mut conn)!
	assert response.ends_with('\r\n\r\nWikipedia'), 'expected the decoded body, got ${response}'

	// The borrowed accessor sees the decoded bytes too, so the handler that avoids a
	// copy still gets the body the client sent.
	conn.write_string('POST /raw-body HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n' +
		'4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n')!
	raw := read_response(mut conn)!
	assert raw.ends_with('\r\n\r\nWikipedia'), 'expected the borrowed body, got ${raw}'

	// An empty chunked body decodes to an empty body, and the connection survives
	// it, so the decoding cannot have consumed bytes outside the request.
	conn.write_string('POST /body HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n')!
	empty := read_response(mut conn)!
	conn.close()!
	assert empty.contains('Content-Length: 0\r\n'), 'expected a zero length, got ${empty}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_keep_alive_answers_pipelined_requests proves one connection serves more
// than one request: both requests of a single write are answered, in order, and
// the connection is not closed.
fn test_keep_alive_answers_pipelined_requests() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /probe HTTP/1.1\r\nHost: localhost\r\n\r\n' +
		'GET /echo HTTP/1.1\r\nHost: localhost\r\nX-Probe-19: second\r\n\r\n')!
	// The reactor answers a batch in one send, so one read may hold both
	// responses; the helper waits for the second one instead of assuming a split.
	text := read_responses(mut conn, 2)!
	conn.close()!
	first := text.index('HTTP/1.1 ') or { -1 }
	second := text.last_index('HTTP/1.1 ') or { -1 }
	assert first >= 0 && second > first, 'expected two responses, got ${text}'
	assert text[first..second].ends_with('\r\n\r\nno-copies'), 'expected the first response, got ${text}'
	assert text[second..].ends_with('\r\n\r\nsecond'), 'expected the second response, got ${text}'
	assert !text.contains('Connection: close'), 'expected a kept-alive connection, got ${text}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_wrong_method_answers_405_with_allow is the wire half of the 405: the
// status line, the `Allow` header and the rendered body reach the client.
fn test_a_wrong_method_answers_405_with_allow() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /body HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	response := read_response(mut conn)!
	conn.close()!
	assert response.starts_with('HTTP/1.1 405 Method Not Allowed\r\n'), 'expected a 405, got ${response[..40]}'
	assert response.contains('Allow: POST, OPTIONS\r\n'), 'expected the allowed methods, got ${response}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_options_lists_the_allowed_methods proves the dispatcher answers OPTIONS
// for a path without a registered handler: a 204 with `Allow`, no body and a
// reusable connection.
fn test_options_lists_the_allowed_methods() {
	app, addr, done := start(vix.Limits{})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('OPTIONS /body HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 204 No Content\r\n'), 'expected a 204, got ${head[..40]}'
	assert head.contains('Allow: POST, OPTIONS\r\n'), 'expected the allowed methods, got ${head}'
	assert !head.contains('Content-Length'), 'expected no body framing, got ${head}'

	// A 204 carries no body, so the next request on the same connection must not
	// read one as part of the previous response.
	conn.write_string('POST /body HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nhi')!
	after := read_response(mut conn)!
	conn.close()!
	assert after.ends_with('\r\n\r\nhi'), 'expected the connection to survive OPTIONS, got ${after}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_range_request_serves_the_requested_bytes is the wire half of the
// adapter's range support: a `File` answers a satisfiable range with a 206 and
// the requested slice, an unsatisfiable one with a 416, and the header still
// reaches a handler that wants it.
fn test_a_range_request_serves_the_requested_bytes() {
	path := temp_file('range.txt', 'x'.repeat(100))!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	app, addr, done := start_state(vix.Limits{}, &State{
		file_path: path
	})!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /range HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-9\r\n\r\n')!
	header := read_response(mut conn)!
	assert header.ends_with('\r\n\r\nbytes=0-9'), 'expected the Range header, got ${header}'

	conn.write_string('GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=10-14\r\n\r\n')!
	partial := read_response(mut conn)!
	assert partial.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${partial[..40]}'
	assert partial.contains('Content-Range: bytes 10-14/100\r\n'), 'expected the range, got ${partial}'
	assert partial.contains('Content-Length: 5\r\n'), 'expected the slice length, got ${partial}'
	assert partial.ends_with('\r\n\r\nxxxxx'), 'expected five bytes, got ${partial}'

	conn.write_string('GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=-5\r\n\r\n')!
	suffix := read_response(mut conn)!
	assert suffix.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${suffix[..40]}'
	assert suffix.contains('Content-Range: bytes 95-99/100\r\n'), 'expected the suffix range, got ${suffix}'
	assert suffix.ends_with('\r\n\r\nxxxxx'), 'expected the suffix bytes, got ${suffix}'

	conn.write_string('GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=200-300\r\n\r\n')!
	unsatisfiable := read_response(mut conn)!
	conn.close()!
	assert unsatisfiable.starts_with('HTTP/1.1 416 Range Not Satisfiable\r\n'), 'expected a 416, got ${unsatisfiable[..40]}'
	assert unsatisfiable.contains('Content-Range: bytes */100\r\n'), 'expected the file size, got ${unsatisfiable}'

	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

fn test_a_large_range_is_streamed_without_buffering_the_file() {
	path := temp_file('large-range.bin', 'x'.repeat(128 * 1024))!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	app, addr, done := start_state(vix.Limits{}, &State{
		file_path: path
	})!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=1-\r\n\r\n')!
	partial := read_response(mut conn)!
	assert partial.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${partial[..40]}'
	assert partial.contains('Content-Range: bytes 1-131071/131072\r\n'), 'expected the sliced range, got ${partial}'
	assert partial.contains('Connection: close\r\n'), 'expected a streamed range to close the connection'
	assert partial.ends_with('\r\n\r\n' + 'x'.repeat(128 * 1024 - 1)), 'expected the sliced range body'
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_handler_selected_range_is_the_representation pins the adapter half of
// the slice-as-representation rule: a plain 200 serves the slice, and a request
// range selects bytes inside it.
fn test_a_handler_selected_range_is_the_representation() {
	path := temp_file('handler-range-wire.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	app, addr, done := start_state(vix.Limits{}, &State{
		file_path: path
	})!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /file-range HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	whole := read_response(mut conn)!
	assert whole.starts_with('HTTP/1.1 200 OK\r\n'), whole[..40]
	assert whole.contains('Content-Length: 4\r\n'), whole
	assert whole.ends_with('\r\n\r\n2345'), whole

	conn.write_string('GET /file-range HTTP/1.1\r\nHost: localhost\r\nRange: bytes=1-2\r\n\r\n')!
	partial := read_response(mut conn)!
	assert partial.starts_with('HTTP/1.1 206 Partial Content\r\n'), partial[..40]
	assert partial.contains('Content-Range: bytes 1-2/4\r\n'), partial
	assert partial.ends_with('\r\n\r\n34'), partial
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_shutdown_lets_the_running_request_finish is the adapter half of the
// graceful shutdown: a request that is already running completes, and the
// listener is closed once the shutdown returns.
fn test_a_shutdown_lets_the_running_request_finish() {
	state := &State{}
	app, addr, done := start_state(vix.Limits{}, state)!

	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	mut entered := false
	for _ in 0 .. 400 {
		if stdatomic.load_u64(&state.entered) != 0 {
			entered = true
			break
		}
		time.sleep(2 * time.millisecond)
	}
	assert entered, 'the slow handler did not start'

	mut stopped := chan string{}
	spawn stop_server(app, stopped)
	response := read_response(mut conn)!
	conn.close()!
	assert response.ends_with('\r\n\r\ndone'), 'expected the running request to finish, got ${response}'
	stop_error := <-stopped
	assert stop_error == '', 'expected a clean shutdown, got ${stop_error}'

	mut refused := false
	if mut fresh := net.dial_tcp(addr) {
		fresh.close() or {}
	} else {
		refused = true
	}
	assert refused, 'expected the listener to be closed after a shutdown'

	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_shutdown_timeout_is_an_error proves the adapter reports a request that
// outlives the deadline instead of returning success while the handler is live.
fn test_a_shutdown_timeout_is_an_error() {
	state := &State{}
	app := build_state(vix.Limits{}, state)!
	app.configure(shutdown_timeout: 20 * time.millisecond)
	addr := free_addr()!
	mut done := chan string{}
	spawn run_server(app, addr, done)
	assert wait_listening(addr, done)!, 'the fast server did not listen'
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	mut entered := false
	for _ in 0 .. 400 {
		if stdatomic.load_u64(&state.entered) != 0 {
			entered = true
			break
		}
		time.sleep(2 * time.millisecond)
	}
	assert entered, 'the slow handler did not start'
	mut timed_out := false
	app.stop() or { timed_out = err.msg().contains('timed out') }
	assert timed_out, 'a live request at the deadline must return a timeout error'
	response := read_response(mut conn)!
	conn.close()!
	assert response.ends_with('\r\n\r\ndone'), 'the handler must still finish, got ${response}'
	_ := <-done
}

// stop_server waits for the shutdown and reports the error it returned, so the
// test can prove the drain was clean and not only that the request arrived.
fn stop_server(app &vix.App, finished chan string) {
	mut message := ''
	app.stop() or { message = err.msg() }
	finished <- message
}

fn run_server(app &vix.App, addr string, done chan string) {
	mut message := ''
	app.run(new(Options{
		addr: addr
	})) or { message = err.msg() }
	done <- message
}

fn request_with_headers(path string, count int) string {
	mut sb := strings.new_builder(64 + count * 24)
	sb.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\n')
	for i in 0 .. count {
		sb.write_string('X-Probe-${i}: value-${i}\r\n')
	}
	sb.write_string('\r\n')
	return sb.str()
}

// read_response reads one HTTP/1.1 response: the head up to CRLFCRLF and then the
// number of body bytes its Content-Length declares. The server keeps the
// connection alive, so reading to EOF would block.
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

// read_head reads one response head, which is all a HEAD response carries. It
// reads one byte at a time so it cannot consume the first bytes of a body or of
// a takeover echo that arrives in the same segment as the head.
fn read_head(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 1}
	for {
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed before the head was complete')
		}
		acc << buf[..n]
		if acc.len >= 4 && acc[acc.len - 4..].bytestr() == '\r\n\r\n' {
			return acc.bytestr()
		}
	}
}

// read_responses reads until `count` responses arrived on a kept-alive
// connection, including the ones the server batched into a single send.
fn read_responses(mut conn net.TcpConn, count int) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for {
		text := acc.bytestr()
		if text.count('HTTP/1.1 ') >= count {
			return text
		}
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed after ${text.count('HTTP/1.1 ')} of ${count} responses')
		}
		acc << buf[..n]
	}
}

// read_exact reads exactly `count` bytes from the connection, so a takeover test
// compares the echo instead of whatever one read happened to return. Each read
// asks only for the bytes still missing, so it cannot take the start of the next
// frame or message.
fn read_exact(mut conn net.TcpConn, count int) !string {
	mut acc := []u8{cap: count}
	for acc.len < count {
		mut buf := []u8{len: count - acc.len}
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed after ${acc.len} of ${count} bytes')
		}
		acc << buf[..n]
	}
	return acc.bytestr()
}

// test_takeover_writes_through_the_connection_and_closes_it drives a handler that
// takes the connection away, writes its own head and echoes one read. The adapter
// writes no response of its own, and the connection ends when the handler returns.
fn test_takeover_writes_through_the_connection_and_closes_it() {
	app, addr, done := start(vix.Limits{})!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /takeover-echo HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols'), 'expected the handler head, got "${head}"'
	assert !head.contains('Content-Length'), 'the adapter must not frame a takeover, got "${head}"'
	conn.write_string('ping')!
	echo := read_exact(mut conn, 4)!
	assert echo == 'ping', 'expected the echo, got "${echo}"'
	rest := read_to_eof(mut conn)!
	assert rest == '', 'the adapter must close a takeover connection, got "${rest}"'
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_panic_after_a_takeover_closes_without_a_500 proves the adapter reads the
// takeover mark before it looks at the body: the core rendered a 500 into the
// context, but the handler already owns the wire, so the connection closes with
// the bytes the handler wrote and nothing else.
fn test_a_panic_after_a_takeover_closes_without_a_500() {
	app, addr, done := start(vix.Limits{})!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /takeover-panic HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols'), 'expected the handler head, got "${head}"'
	rest := read_to_eof(mut conn)!
	assert !rest.contains('500'), 'a panic after a takeover must not write a 500, got "${rest}"'
	assert rest == '', 'expected the connection to close with no response, got "${rest}"'
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_detached_connection_survives_the_handler returns from the handler before
// the reply is written: the connection belongs to the spawned writer, so neither
// the adapter's close nor the worker's reuse of its wrapper may touch it.
fn test_a_detached_connection_survives_the_handler() {
	app, addr, done := start(vix.Limits{})!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /detach HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	reply := read_response(mut conn)!
	assert reply.contains('\r\n\r\nlate'), 'expected the detached reply, got "${reply}"'
	conn.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// test_a_client_that_hangs_up_mid_echo_does_not_kill_the_server closes the socket
// under a handler that is blocked in `read`: the EOF ends the loop, the adapter
// closes the connection and the worker serves the next request.
fn test_a_client_that_hangs_up_mid_echo_does_not_kill_the_server() {
	app, addr, done := start(vix.Limits{})!
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /takeover-loop HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	head := read_head(mut conn)!
	assert head.starts_with('HTTP/1.1 101 Switching Protocols'), 'expected the handler head, got "${head}"'
	conn.write_string('ping')!
	echo := read_exact(mut conn, 4)!
	assert echo == 'ping', 'expected the echo, got "${echo}"'
	conn.close()!
	mut probe := net.dial_tcp(addr)!
	reply := exchange(mut probe, '/probe')!
	assert reply.contains('no-copies'), 'the server must keep serving after a hang-up, got "${reply}"'
	probe.close()!
	app.stop()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

// read_to_eof reads until the server closes the connection, which is what a
// stream does after its terminator.
fn read_to_eof(mut conn net.TcpConn) !string {
	mut acc := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := conn.read(mut buf) or {
			// The server closes the connection after the terminator, so EOF is the
			// end of the body, not a failure.
			if err is io.Eof {
				return acc.bytestr()
			}
			return error('read failed: ${err.msg()}')
		}
		acc << buf[..n]
	}
}

// decode_chunked returns the body of a chunked response and proves the terminator
// arrived, so a test cannot pass on a truncated body.
fn decode_chunked(raw string) !string {
	head_end := raw.index('\r\n\r\n') or { return error('no head in "${raw}"') }
	mut rest := raw[head_end + 4..]
	mut body := ''
	for {
		line_end := rest.index('\r\n') or { return error('truncated chunk size') }
		size := strconv.parse_int(rest[..line_end], 16, 32) or {
			return error('bad chunk size "${rest[..line_end]}"')
		}
		rest = rest[line_end + 2..]
		if size == 0 {
			return body
		}
		if rest.len < size + 2 {
			return error('truncated chunk')
		}
		body += rest[..size]
		rest = rest[size + 2..]
	}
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

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

// start binds a server to a free port and waits until it answers. A port taken
// between `free_addr` and the bind makes `run` return an error; that attempt is
// retried with a fresh app, because fasthttp cannot report the port it bound when
// asked for 0. A timeout without a returned error is a real failure, not a race.
fn start(limits vix.Limits) !(&vix.App, string, chan string) {
	return start_state(limits, &State{})
}

fn start_state(limits vix.Limits, state &State) !(&vix.App, string, chan string) {
	return start_with(limits, state)
}

fn start_with(limits vix.Limits, state &State) !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		app := build_state(limits, state)!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// exchange sends one keep-alive request and reads its response. The connection
// stays open, so a loop exercises the same worker and connection buffer.
fn exchange(mut conn net.TcpConn, path string) !string {
	conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	return read_response(mut conn)
}

// rss_kb returns the resident set size of this process in kilobytes, or -1 when
// the platform cannot report it. `ps` is present on the supported platforms.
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

// wait_listening reports whether the server answers. A message on `done` means
// `run` returned, so the attempt lost the port and the caller may retry.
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

fn test_map_request_splits_the_target() {
	req := fasthttp.decode_http_request('GET /users/42?page=2&x=%2F HTTP/1.1\r\nHost: example\r\n\r\n'.bytes())!
	mut raw := vix.RawRequest{}
	map_request(mut raw, req, vix.Conn(unsafe { nil }))!
	assert raw.method == 'GET'.bytes(), 'expected GET, got ${raw.method.bytestr()}'
	assert raw.path == '/users/42'.bytes(), 'expected /users/42, got ${raw.path.bytestr()}'
	assert raw.query == 'page=2&x=%2F'.bytes(), 'expected the bare query, got ${raw.query.bytestr()}'
	assert raw.headers == 'Host: example'.bytes(), 'expected the raw header block, got ${raw.headers.bytestr()}'
}

fn test_map_request_without_a_query() {
	req := fasthttp.decode_http_request('GET /health HTTP/1.1\r\n\r\n'.bytes())!
	mut raw := vix.RawRequest{}
	map_request(mut raw, req, vix.Conn(unsafe { nil }))!
	assert raw.path == '/health'.bytes(), 'expected /health, got ${raw.path.bytestr()}'
	assert raw.query.len == 0, 'expected no query, got ${raw.query.bytestr()}'
}

fn test_map_request_borrows_the_body() {
	req := fasthttp.decode_http_request('POST /upload HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello'.bytes())!
	mut raw := vix.RawRequest{}
	map_request(mut raw, req, vix.Conn(unsafe { nil }))!
	assert raw.body_length() == 5, 'expected the body, got ${raw.body_length()} bytes'
	match raw.source {
		vix.Buffered {
			assert raw.source.data == 'hello'.bytes()
		}
		else {
			assert false, 'expected a buffered body'
		}
	}
}

fn test_map_request_decodes_a_chunked_body() {
	req := fasthttp.decode_http_request('POST /upload HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n'.bytes())!
	mut raw := vix.RawRequest{}
	map_request(mut raw, req, vix.Conn(unsafe { nil }))!
	match raw.source {
		vix.Buffered {
			assert raw.source.data == 'Wikipedia'.bytes(), 'expected the decoded body'
		}
		else {
			assert false, 'expected a buffered body'
		}
	}
}

fn test_chunked_request_reads_the_header_name() {
	assert chunked_request('Transfer-Encoding: chunked'.bytes())
	assert chunked_request('Host: x\r\nTRANSFER-ENCODING: chunked'.bytes())
	assert !chunked_request('Host: x\r\nX-Transfer-Encoding: chunked'.bytes())
	assert !chunked_request('Content-Length: 3'.bytes())
}

fn file_resp(path string) vix.Reply {
	return vix.Reply{
		body: vix.File{
			path: path
		}
	}
}

fn stream_resp(produce vix.StreamProducer) vix.Reply {
	return vix.Reply{
		body: vix.Stream{
			produce: produce
		}
	}
}

fn with_status(r vix.Reply, code int) vix.Reply {
	mut out := r
	out.status = code
	return out
}

// ctx_of copies a response snapshot into a context, so a writer test can call the
// real writer with the shape the dispatcher produces.
fn ctx_of(response vix.Reply) vix.Ctx {
	mut c := vix.Ctx{}
	c.resp.status = response.status
	c.resp.body = response.body
	c.resp.content_type = response.content_type
	return c
}

// write_file_simple is `write_file` for a response without a header block.
fn write_file_simple(mut out []u8, response vix.Reply, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, path string) {
	mut c := ctx_of(response)
	write_file(mut out, &c, raw, mut ctl, path, '')
}

// write_stream_simple is `write_stream` for a response without a header block.
fn write_stream_simple(mut out []u8, response vix.Reply, method []u8, req fasthttp.HttpRequest, mut ctl fasthttp.ResponseControl) {
	mut c := ctx_of(response)
	write_stream(mut out, &c, method, req, mut ctl, '')
}

fn test_dechunk_decodes_uppercase_sizes_in_place() {
	mut body := '4\r\nWiki\r\nA\r\n0123456789\r\n0\r\n\r\n'.bytes()
	length := dechunk(mut body)!
	assert length == 14, 'expected 14 bytes, got ${length}'
	assert body[..length] == 'Wiki0123456789'.bytes(), 'expected the decoded body, got ${body[..length].bytestr()}'
}

fn test_dechunk_rejects_a_truncated_chunk() {
	mut body := '5\r\nWiki\r\n'.bytes()
	mut failed := false
	dechunk(mut body) or { failed = true }
	assert failed, 'expected a truncated chunk to be an error'
}

fn test_dechunk_rejects_an_overflowing_chunk_size() {
	mut body := '10000000000000000\r\nx\r\n'.bytes()
	mut failed := false
	dechunk(mut body) or { failed = true }
	assert failed, 'expected an overflowing chunk size to be an error'
}

fn test_chunk_size_rejects_a_chunk_larger_than_the_remaining_body() {
	body := '8\r\nX\r\n\r\n'.bytes()
	mut failed := false
	chunk_size(body, 0) or { failed = true }
	assert failed, 'expected a chunk larger than the remaining body to be an error'
}

fn test_shutdown_before_run_returns() {
	addr := free_addr()!
	mut transport := new(Options{
		addr: addr
	})
	transport.shutdown(time.second)!
	app := build(vix.Limits{})!
	opts := vix.Options{
		shutdown_timeout: 200 * time.millisecond
		limits:           vix.Limits{}.resolved()
	}
	mut done := chan bool{}
	spawn fn [mut transport, app, opts, done] () {
		transport.run(app, opts) or {}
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
	assert returned, 'fast run did not return after shutdown before run'
}

fn test_write_file_body_serves_a_handler_selected_range() {
	path := temp_file('handler-range.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut ctl := fasthttp.ResponseControl{}
	mut c := vix.Ctx{}
	c.resp.file_range(path, vix.FileRange{
		offset: 2
		length: 4
	})
	file := vix.File{
		path:  path
		range: vix.FileRange{
			offset: 2
			length: 4
		}
	}
	mut scratch := kit.Worker{}
	mut out := []u8{}
	write_file_body(mut out, &c, &vix.RawRequest{ method: 'GET'.bytes() }, mut ctl, file, '',
		mut scratch)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${text}'
	assert text.contains('Content-Length: 4\r\n'), 'expected the slice length, got ${text}'
	assert text.contains('Accept-Ranges: bytes\r\n'), 'expected range support, got ${text}'
	assert text.ends_with('\r\n\r\n2345'), 'expected the slice, got ${text}'
	assert ctl.file_path == '', 'expected no sendfile for a slice, got "${ctl.file_path}"'

	// A request range is resolved against the handler-selected slice.
	out.clear()
	partial_raw := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=1-2\r\n'.bytes()
	}
	write_file_body(mut out, &c, partial_raw, mut ctl, file, '', mut scratch)
	partial := out.bytestr()
	assert partial.starts_with('HTTP/1.1 206 Partial Content\r\n'), partial
	assert partial.contains('Content-Range: bytes 1-2/4\r\n'), partial
	assert partial.ends_with('\r\n\r\n34'), partial

	out.clear()
	unsat := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=99-\r\n'.bytes()
	}
	write_file_body(mut out, &c, unsat, mut ctl, file, '', mut scratch)
	unsat_text := out.bytestr()
	assert unsat_text.starts_with('HTTP/1.1 416 Range Not Satisfiable\r\n'), 'expected a 416, got ${unsat_text}'
	assert unsat_text.contains('Content-Range: bytes */4\r\n'), unsat_text

	out.clear()
	bad := vix.File{
		path:  path
		range: vix.FileRange{
			offset: 2
			length: 99
		}
	}
	write_file_body(mut out, &c, &vix.RawRequest{ method: 'GET'.bytes() }, mut ctl, bad, '',
		mut scratch)
	bad_text := out.bytestr()
	assert bad_text.starts_with('HTTP/1.1 500 Internal Server Error\r\n'), 'expected a 500, got ${bad_text}'

	out.clear()
	whole := vix.File{
		path:  path
		range: vix.FileRange{
			offset: 0
		}
	}
	write_file_body(mut out, &c, &vix.RawRequest{ method: 'GET'.bytes() }, mut ctl, whole, '',
		mut scratch)
	whole_text := out.bytestr()
	assert whole_text.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${whole_text}'
	assert ctl.file_path == path, 'expected sendfile for an explicit whole-file range, got "${ctl.file_path}"'
}

fn test_write_file_body_answers_head_and_streams_a_large_handler_range() {
	path := temp_file('large-handler-range.bin', 'x'.repeat(70 * 1024))!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut ctl := fasthttp.ResponseControl{}
	mut c := vix.Ctx{}
	file := vix.File{
		path:  path
		range: vix.FileRange{
			offset: 10
			length: 70 * 1024 - 10
		}
	}
	mut scratch := kit.Worker{}
	mut out := []u8{}
	write_file_body(mut out, &c, &vix.RawRequest{ method: 'HEAD'.bytes() }, mut ctl, file, '',
		mut scratch)
	head := out.bytestr()
	assert head.starts_with('HTTP/1.1 200 OK\r\n'), head
	assert head.contains('Content-Length: ${70 * 1024 - 10}\r\n'), head
	assert head.ends_with('\r\n\r\n'), 'expected no body for HEAD, got ${head}'
	assert ctl.file_path == '', 'expected no sendfile for HEAD, got "${ctl.file_path}"'

	out.clear()
	mut ctl2 := fasthttp.ResponseControl{}
	conn := &RecordingConn{}
	raw := &vix.RawRequest{
		method: 'GET'.bytes()
		conn:   conn
	}
	write_file_body(mut out, &c, raw, mut ctl2, file, '', mut scratch)
	assert ctl2.takeover_mode == .reusable, 'expected the reactor to close, got ${ctl2.takeover_mode}'
	assert ctl2.should_close, 'expected a streamed slice to close the connection'
	assert conn.closes == 0, 'the writer must not close the descriptor before the adapter detaches it'
	assert conn.writes > 0, 'expected the slice to be written'
}

fn test_write_file_serves_a_handler_chosen_416_body() {
	path := temp_file('handler-416.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut c := vix.Ctx{}
	c.resp.status = 416
	c.resp.file(path)
	mut scratch := kit.Worker{}
	mut ctl := fasthttp.ResponseControl{}
	mut out := []u8{}
	write_file_body(mut out, &c, &vix.RawRequest{ method: 'GET'.bytes() }, mut ctl, vix.File{
		path: path
	}, '', mut scratch)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 416 Range Not Satisfiable\r\n'), 'expected a handler 416, got ${text}'
	assert text.contains('Content-Length: 10\r\n'), 'expected the file length, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for a handler 416 body, got "${ctl.file_path}"'
}

fn test_write_file_sends_the_path_and_its_length() {
	path := temp_file('body.txt', 'hello')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{ method: 'GET'.bytes() }, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'expected a 200, got ${text}'
	assert text.contains('Content-Length: 5\r\n'), 'expected the file length, got ${text}'
	assert text.contains('Content-Type: text/plain; charset=utf-8\r\n'), 'expected the guessed type, got ${text}'
	assert text.contains('Accept-Ranges: bytes\r\n'), 'expected range support, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body, got ${text}'
	assert ctl.file_path == path, 'expected the path for sendfile, got "${ctl.file_path}"'
}

fn test_write_file_keeps_the_length_but_not_the_path_for_head() {
	path := temp_file('head.txt', 'hello')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{ method: 'HEAD'.bytes() }, mut ctl, path)
	text := out.bytestr()
	assert text.contains('Content-Length: 5\r\n'), 'expected the GET length, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body, got ${text}'
	assert ctl.file_path == '', 'expected no sendfile for HEAD, got "${ctl.file_path}"'
}

fn test_write_file_lets_the_handler_override_the_type() {
	path := temp_file('page.html', '<p>x</p>')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	mut c := vix.Ctx{}
	c.resp.append_header(.content_type, 'text/x-custom')!
	c.resp.file(path)
	write_file(mut out, &c, &vix.RawRequest{
		method: 'GET'.bytes()
	}, mut ctl, path, '')
	text := out.bytestr()
	assert text.contains('Content-Type: text/x-custom\r\n'), 'expected the handler type, got ${text}'
	assert text.count('Content-Type') == 1, 'expected one Content-Type, got ${text}'
}

fn test_write_file_answers_a_byte_range() {
	path := temp_file('range.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Host: x\r\nRange: bytes=2-5\r\n'.bytes()
	}
	write_file_simple(mut out, file_resp(path), raw, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${text}'
	assert text.contains('Content-Range: bytes 2-5/10\r\n'), 'expected the range, got ${text}'
	assert text.contains('Accept-Ranges: bytes\r\n'), 'expected range support, got ${text}'
	assert text.contains('Content-Length: 4\r\n'), 'expected the slice length, got ${text}'
	assert text.ends_with('\r\n\r\n2345'), 'expected the slice, got ${text}'
	assert ctl.file_path == '', 'expected no sendfile for a range, got "${ctl.file_path}"'
}

fn test_write_file_ignores_a_range_on_a_non_get_method() {
	path := temp_file('post-range.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'POST'.bytes()
		headers: 'Range: bytes=2-5\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'expected the whole file, got ${text}'
	assert text.contains('Content-Length: 10\r\n'), 'expected the file length, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for the whole file, got "${ctl.file_path}"'
}

fn test_write_file_sends_a_full_range_as_sendfile() {
	path := temp_file('full-range.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=0-\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${text}'
	assert text.contains('Content-Range: bytes 0-9/10\r\n'), 'expected the range, got ${text}'
	assert text.contains('Accept-Ranges: bytes\r\n'), 'expected range support, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for the full range, got "${ctl.file_path}"'
}

fn test_write_file_answers_a_suffix_and_an_open_range() {
	path := temp_file('suffix.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=-3\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.contains('Content-Range: bytes 7-9/10\r\n'), 'expected the suffix range, got ${text}'
	assert text.ends_with('\r\n\r\n789'), 'expected the suffix bytes, got ${text}'

	out.clear()
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=7-\r\n'.bytes()
	}, mut ctl, path)
	text2 := out.bytestr()
	assert text2.contains('Content-Range: bytes 7-9/10\r\n'), 'expected the open range, got ${text2}'
	assert text2.ends_with('\r\n\r\n789'), 'expected the open-range bytes, got ${text2}'
}

fn test_write_file_answers_416_for_an_unsatisfiable_range() {
	path := temp_file('unsat.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=20-30\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 416 Range Not Satisfiable\r\n'), 'expected a 416, got ${text}'
	assert text.contains('Content-Range: bytes */10\r\n'), 'expected the file size, got ${text}'
	assert text.contains('Accept-Ranges: bytes\r\n'), 'expected range support, got ${text}'
	assert text.contains('Content-Length: 0\r\n'), 'expected an empty body, got ${text}'
	assert ctl.file_path == '', 'expected no sendfile, got "${ctl.file_path}"'
}

fn test_write_file_ignores_a_multi_range() {
	path := temp_file('multi.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=0-1,3-4\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'expected the whole file, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for a multi-range, got "${ctl.file_path}"'
}

// validated_file builds a response for `path` that carries the validators a static
// middleware would write, so an `If-Range` test compares against real values.
fn validated_file(path string, etag string, modified string) vix.Ctx {
	mut c := vix.Ctx{}
	c.resp.file(path)
	if etag != '' {
		c.resp.append_header(.etag, etag) or { panic(err) }
	}
	if modified != '' {
		c.resp.append_header(.last_modified, modified) or { panic(err) }
	}
	return c
}

fn test_if_range_with_the_modification_date_serves_the_range() {
	path := temp_file('if-range.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	modified := 'Wed, 09 Dec 2026 01:00:00 GMT'
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	mut c := validated_file(path, 'W/"10-1"', modified)
	write_file(mut out, &c, &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=2-5\r\nIf-Range: ${modified}\r\n'.bytes()
	}, mut ctl, path, '')
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${text}'
	assert text.contains('Content-Range: bytes 2-5/10\r\n'), 'expected the range, got ${text}'
}

fn test_if_range_with_a_stale_date_sends_the_whole_file() {
	path := temp_file('if-range-stale.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	mut c := validated_file(path, 'W/"10-1"', 'Wed, 09 Dec 2026 01:00:00 GMT')
	write_file(mut out, &c, &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=2-5\r\nIf-Range: Thu, 01 Jan 1970 00:00:00 GMT\r\n'.bytes()
	}, mut ctl, path, '')
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'a stale validator restarts the download, got ${text}'
	assert text.contains('Content-Length: 10\r\n'), 'expected the whole file, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for the whole file, got "${ctl.file_path}"'
}

fn test_if_range_with_a_weak_tag_sends_the_whole_file() {
	path := temp_file('if-range-weak.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	mut c := validated_file(path, 'W/"10-1"', '')
	write_file(mut out, &c, &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=2-5\r\nIf-Range: W/"10-1"\r\n'.bytes()
	}, mut ctl, path, '')
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'a weak tag cannot vouch for a range, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for the whole file, got "${ctl.file_path}"'
}

fn test_if_range_without_a_validator_sends_the_whole_file() {
	path := temp_file('if-range-bare.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=2-5\r\nIf-Range: "10-1"\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK\r\n'), 'a bare File has no validator, got ${text}'
	assert ctl.file_path == path, 'expected sendfile for the whole file, got "${ctl.file_path}"'
}

fn test_write_file_keeps_the_range_head_for_head() {
	path := temp_file('head-range.txt', '0123456789')!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp(path), &vix.RawRequest{
		method:  'HEAD'.bytes()
		headers: 'Range: bytes=2-5\r\n'.bytes()
	}, mut ctl, path)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 206 Partial Content\r\n'), 'expected a 206, got ${text}'
	assert text.contains('Content-Length: 4\r\n'), 'expected the slice length, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body, got ${text}'
	assert ctl.file_path == '', 'expected no sendfile for HEAD, got "${ctl.file_path}"'
}

struct RangeCase {
	header string
	size   i64
	kind   ihttp.RangeKind
	start  i64
	length i64
}

const range_cases = [
	RangeCase{'', 10, .none, 0, 0},
	RangeCase{'bytes=0-0', 10, .partial, 0, 1},
	RangeCase{'bytes=2-5', 10, .partial, 2, 4},
	RangeCase{'bytes=7-', 10, .partial, 7, 3},
	RangeCase{'bytes=-3', 10, .partial, 7, 3},
	RangeCase{'bytes=-20', 10, .partial, 0, 10},
	RangeCase{'bytes=10-20', 10, .unsatisfiable, 0, 0},
	RangeCase{'bytes=5-2', 10, .none, 0, 0},
	RangeCase{'bytes=-0', 10, .unsatisfiable, 0, 0},
	RangeCase{'bytes=0-1,3-4', 10, .none, 0, 0},
	RangeCase{'items=0-1', 10, .none, 0, 0},
	RangeCase{'bytes=abc', 10, .none, 0, 0},
	RangeCase{'bytes=abc', 0, .none, 0, 0},
	RangeCase{'bytes=0-0', 0, .unsatisfiable, 0, 0},
	RangeCase{'bytes=999999999999999999999-', 10, .unsatisfiable, 0, 0},
	RangeCase{'bytes=0-999999999999999999999', 10, .partial, 0, 10},
	RangeCase{'bytes=-999999999999999999999', 10, .partial, 0, 10},
	RangeCase{'BYTES=0-0', 10, .partial, 0, 1},
]

@[assert_continues]
fn test_parse_range() {
	for c in range_cases {
		got := ihttp.parse_range(c.header, c.size)
		assert got.kind == c.kind, '${c.header}: expected ${c.kind}, got ${got.kind}'
		assert got.start == c.start, '${c.header}: expected start ${c.start}, got ${got.start}'
		assert got.length == c.length, '${c.header}: expected length ${c.length}, got ${got.length}'
	}
}

fn test_write_file_answers_500_for_an_unreadable_path() {
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	write_file_simple(mut out, file_resp('/nonexistent/vix/file.txt'), &vix.RawRequest{
		method: 'GET'.bytes()
	}, mut ctl, '/nonexistent/vix/file.txt')
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 500 Internal Server Error\r\n'), 'expected a 500, got ${text}'
	assert ctl.file_path == '', 'expected no sendfile, got "${ctl.file_path}"'
}

// RecordingConn is a fake vix.Conn for a writer that must leave closing to the
// adapter. It records how many writes and closes the writer performed.
@[heap]
struct RecordingConn {
mut:
	writes int
	closes int
}

fn (mut c RecordingConn) read(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	return 0
}

fn (mut c RecordingConn) write(data []u8) !int {
	c.writes++
	return data.len
}

fn (mut c RecordingConn) close() ! {
	c.closes++
}

fn (mut c RecordingConn) set_read_timeout(_ time.Duration) {}

fn (mut c RecordingConn) set_write_timeout(_ time.Duration) {}

fn test_write_range_stream_leaves_the_descriptor_to_the_adapter() {
	path := temp_file('large-range-unit.bin', 'x'.repeat(70 * 1024))!
	defer {
		os.rmdir_all(os.dir(path)) or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	conn := &RecordingConn{}
	raw := &vix.RawRequest{
		method:  'GET'.bytes()
		headers: 'Range: bytes=0-69999\r\n'.bytes()
		conn:    conn
	}
	write_file_simple(mut out, file_resp(path), raw, mut ctl, path)
	assert ctl.takeover_mode == .reusable, 'expected the reactor to close, got ${ctl.takeover_mode}'
	assert ctl.should_close, 'expected the streamed range to close the connection'
	assert conn.closes == 0, 'the writer must not close the descriptor before the adapter detaches it'
	assert conn.writes > 0, 'expected the range to be written'
}

fn test_write_stream_leaves_the_descriptor_to_the_adapter() {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer {
		listener.close() or {}
	}
	port := listener.addr()!.str().all_after_last(':')
	mut client := net.dial_tcp('127.0.0.1:${port}')!
	defer {
		client.close() or {}
	}
	mut server := listener.accept()!
	defer {
		server.close() or {}
	}
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	mut req := fasthttp.decode_http_request('GET /x HTTP/1.1\r\n\r\n'.bytes())!
	req.client_conn_fd = server.handle
	write_stream_simple(mut out, stream_resp(fn (mut w io.Writer) ! {
		w.write('hi'.bytes())!
	}), 'GET'.bytes(), req, mut ctl)
	assert ctl.takeover_mode == .reusable, 'expected the reactor to close, got ${ctl.takeover_mode}'
	assert ctl.should_close, 'expected the stream to close the connection'
	net.set_blocking(server.handle, false) or {
		assert false, 'the writer must not close the descriptor before the adapter detaches it: ${err.msg()}'
	}
}

fn test_write_stream_answers_500_without_a_producer() {
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	req := fasthttp.decode_http_request('GET /x HTTP/1.1\r\n\r\n'.bytes())!
	write_stream_simple(mut out, vix.Reply{
		body: vix.Stream{}
	}, 'GET'.bytes(), req, mut ctl)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 500 Internal Server Error\r\n'), 'expected a 500, got ${text}'
	assert ctl.takeover_mode == .none, 'expected no takeover, got ${ctl.takeover_mode}'
}

fn test_write_stream_keeps_the_head_for_head() {
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	req := fasthttp.decode_http_request('HEAD /x HTTP/1.1\r\n\r\n'.bytes())!
	write_stream_simple(mut out, stream_resp(fn (mut w io.Writer) ! {
		w.write('never'.bytes())!
	}), 'HEAD'.bytes(), req, mut ctl)
	text := out.bytestr()
	assert !text.contains('Transfer-Encoding'), 'expected no framing for HEAD, got ${text}'
	assert text.ends_with('\r\n\r\n'), 'expected no body, got ${text}'
	assert !text.contains('Connection: close'), 'expected a reusable connection, got ${text}'
	assert ctl.takeover_mode == .none, 'expected no takeover, got ${ctl.takeover_mode}'
}

fn test_write_stream_refuses_a_response_without_a_connection() {
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	mut req := fasthttp.decode_http_request('GET /x HTTP/1.1\r\n\r\n'.bytes())!
	req.client_conn_fd = -1
	write_stream_simple(mut out, stream_resp(fn (mut w io.Writer) ! {
		w.write('never'.bytes())!
	}), 'GET'.bytes(), req, mut ctl)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 500 Internal Server Error\r\n'), 'expected a 500, got ${text}'
	assert ctl.takeover_mode == .none, 'expected no takeover, got ${ctl.takeover_mode}'
}

fn test_write_stream_omits_the_framing_for_no_content() {
	mut out := []u8{}
	mut ctl := fasthttp.ResponseControl{}
	req := fasthttp.decode_http_request('GET /x HTTP/1.1\r\n\r\n'.bytes())!
	write_stream_simple(mut out, with_status(stream_resp(fn (mut w io.Writer) ! {
		w.write('never'.bytes())!
	}), 204), 'GET'.bytes(), req, mut ctl)
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 204 No Content\r\n'), 'expected a 204, got ${text}'
	assert !text.contains('Transfer-Encoding'), 'expected no framing, got ${text}'
	assert !text.contains('Content-Length'), 'expected no length, got ${text}'
	assert !text.contains('Connection: close'), 'expected a reusable connection, got ${text}'
	assert ctl.takeover_mode == .none, 'expected no takeover, got ${ctl.takeover_mode}'
}

// test_put_hex covers the chunk-size field: the zero case that must not be
// emitted, a single digit and a value above one digit.
@[assert_continues]
fn test_put_hex() {
	cases := [
		HexCase{1, '1'},
		HexCase{15, 'f'},
		HexCase{16, '10'},
		HexCase{255, 'ff'},
		HexCase{1048576, '100000'},
	]
	for c in cases {
		mut buf := []u8{}
		vbytes.append_hex_lower(mut buf, c.input)
		got := buf.bytestr()
		assert got == c.expected, '${c.input}: expected "${c.expected}", got "${got}"'
	}
}

struct HexCase {
	input    int
	expected string
}

// temp_file writes `content` to a fresh file under one directory per process and
// returns its path. The caller removes the directory with `os.dir(path)`.
fn temp_file(name string, content string) !string {
	dir := os.join_path(os.temp_dir(), 'vix-fast-${os.getpid()}')
	os.mkdir_all(dir)!
	path := os.join_path(dir, name)
	os.write_file(path, content)!
	return path
}

fn test_parse_addr() {
	cases := [
		AddrCase{':8080', '', 8080, ''},
		AddrCase{'127.0.0.1:3000', '127.0.0.1', 3000, ''},
		AddrCase{'[::1]:9000', '::1', 9000, ''},
		AddrCase{'', '', 0, 'Options.addr'},
		AddrCase{'localhost', '', 0, 'cannot parse listen address'},
		AddrCase{':0', '', 0, 'out of range'},
		AddrCase{':http', '', 0, 'cannot parse the port'},
	]
	for c in cases {
		host, port := parse_addr(c.input) or {
			assert c.want_error != '', '${c.input}: expected a host and a port, got ${err.msg()}'
			assert err.msg().contains(c.want_error), '${c.input}: expected "${c.want_error}", got "${err.msg()}"'
			continue
		}
		assert c.want_error == '', '${c.input}: expected the error "${c.want_error}"'
		assert host == c.host, '${c.input}: expected the host "${c.host}", got "${host}"'
		assert port == c.port, '${c.input}: expected the port ${c.port}, got ${port}'
	}
}

struct AddrCase {
	input      string
	host       string
	port       int
	want_error string
}

// test_app_stop_closes_a_hub_connection is the phase-9 lifecycle over a socket: a
// handler detaches the connection and attaches it to the application's loop, and
// `stop` closes it with the handshake inside the bound.
fn test_app_stop_closes_a_hub_connection() {
	mut app := vix.new(&State{})
	hub_loop := app.hub(close_timeout: 100 * time.millisecond)!
	attached := chan bool{cap: 1}
	app.routes(fn [hub_loop, attached] (mut r vix.Router) ! {
		r.get('/hub', fn [hub_loop, attached] (mut c vix.Ctx) ! {
			conn := c.detach()!
			if conn is hub.Conn {
				hub_conn := conn as hub.Conn
				// The attach runs on the loop thread: the hub's state belongs to
				// the loop, and a request worker must not mutate it.
				hub_loop.post(fn [hub_conn, attached] (mut h hub.Hub) {
					h.attach(hub_conn, hub.Handler{
						on_open: fn (mut cl hub.Client) {
							cl.subscribe('room') or {}
						}
					}) or {}
					attached <- true
				})
			}
		})!
	})!
	addr := free_addr()!
	mut done := chan string{}
	spawn run_server(app, addr, done)
	assert wait_listening(addr, done)!
	mut conn := net.dial_tcp(addr)!
	conn.write_string('GET /hub HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	_ := <-attached
	// A publish is delivered by the loop thread, so the echo proves `run` started
	// the loop and not just that `stop` closed a queued connection.
	hub_loop.publish('room', 'hi'.bytes())
	conn.set_read_timeout(2 * time.second)
	mut echo := []u8{cap: 2}
	mut echo_buf := []u8{len: 2}
	for echo.len < 2 {
		n := conn.read(mut echo_buf)!
		echo << echo_buf[..n]
	}
	assert echo.bytestr() == 'hi', 'expected the publish to reach the attached connection, got "${echo.bytestr()}"'
	start := time.sys_mono_now()
	app.stop()!
	elapsed := time.sys_mono_now() - start
	assert elapsed < 2_000_000_000, 'expected stop within the bound, took ${elapsed} ns'
	conn.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 1}
	conn.read(mut buf) or { assert err is io.Eof, 'expected the hub close, got "${err.msg()}"' }
	conn.close()!
	message := <-done
	assert message == '', 'expected a clean shutdown, got ${message}'
}

fn test_missing_addr_is_an_error() {
	mut transport := new(Options{})
	app := build(vix.Limits{})!
	mut failed := false
	transport.run(app, vix.Options{
		limits: vix.Limits{}.resolved()
	}) or {
		assert err.msg().contains('Options.addr'), err.msg()
		failed = true
	}
	assert failed, 'a fast transport without addr must fail before binding'
}
