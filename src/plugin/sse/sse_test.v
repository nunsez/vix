module sse

import net
import time
import vix
import vix.hub
import vix.http1
import vix.socket_server
import vix.test

// TestConn is a connected socket with both contracts a stream needs: the byte
// stream of `vix.Conn` and the descriptor of `hub.Conn`. An adapter bridges the
// two the same way.
struct TestConn {
mut:
	conn &net.TcpConn
}

fn (c &TestConn) fd() int {
	return c.conn.handle
}

fn (mut c TestConn) read(mut buf []u8) !int {
	return c.conn.read(mut buf)
}

fn (mut c TestConn) write(data []u8) !int {
	return c.conn.write(data)
}

fn (mut c TestConn) close() ! {
	c.conn.close()!
}

fn (mut c TestConn) set_read_timeout(d time.Duration) {
	c.conn.set_read_timeout(d)
}

fn (mut c TestConn) set_write_timeout(d time.Duration) {
	c.conn.set_write_timeout(d)
}

// Clock is a clock a test advances itself, so a heartbeat is driven without a
// real sleep.
struct Clock {
mut:
	ns i64
}

// Pair is a connected TCP pair: `server` is the side the hub owns and `peer` is
// the side the test reads. `reader` is `peer` with a carry buffer, so a read that
// returns more than the caller asked for loses nothing.
struct Pair {
mut:
	listener &net.TcpListener
	peer     &net.TcpConn
	server   &net.TcpConn
	reader   Reader
}

fn tcp_pair() !Pair {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	mut peer := net.dial_tcp(addr.str())!
	mut server := listener.accept()!
	return Pair{
		listener: listener
		peer:     peer
		server:   server
		reader:   Reader{
			conn: peer
		}
	}
}

fn (mut p Pair) close() {
	p.peer.close() or {}
	p.listener.close() or {}
}

// Reader reads a response off a connection. A socket read returns whatever has
// arrived, which may be more than the caller asked for: a handler writes a
// stream's head and its first event back to back, and the two often share one
// segment. The carry buffer keeps the excess, so the next read starts where the
// previous one stopped.
struct Reader {
mut:
	conn  &net.TcpConn
	carry []u8
}

// fill reads one more chunk into the carry buffer.
fn (mut r Reader) fill() ! {
	mut buf := []u8{len: 4096}
	n := r.conn.read(mut buf)!
	if n <= 0 {
		return error('connection closed')
	}
	r.carry << buf[..n]
}

// read_head reads the response head and returns it with the blank line. Bytes
// after the blank line stay in the carry buffer.
fn (mut r Reader) read_head() !string {
	r.conn.set_read_timeout(2 * time.second)
	for {
		idx := r.carry.bytestr().index('\r\n\r\n') or { -1 }
		if idx >= 0 {
			head := r.carry[..idx + 4].bytestr()
			r.carry = r.carry[idx + 4..].clone()
			return head
		}
		r.fill()!
	}
}

// read_n reads exactly `n` bytes with a timeout, taking what the carry buffer
// already holds first, so a missing delivery fails the test instead of hanging it.
// Each read asks only for the bytes still missing, so it cannot take the start of
// the next event.
fn (mut r Reader) read_n(n int) !string {
	r.conn.set_read_timeout(2 * time.second)
	mut out := []u8{cap: n}
	if r.carry.len > 0 {
		take := if r.carry.len < n { r.carry.len } else { n }
		out << r.carry[..take]
		r.carry = r.carry[take..].clone()
	}
	for out.len < n {
		mut buf := []u8{len: n - out.len}
		got := r.conn.read(mut buf)!
		if got == 0 {
			break
		}
		out << buf[..got]
	}
	return out.bytestr()
}

// peer_closed reports whether the peer end saw the connection close without a
// byte in between: a refusal must close the socket and write nothing.
fn peer_closed(mut conn &net.TcpConn) bool {
	conn.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 16}
	n := conn.read(mut buf) or { return true }
	return n == 0
}

// start_sse_churn is start_sse with one worker and a route that allocates in the
// request arena, so a request that follows a detach reuses the arena the stream
// was built in.
fn start_sse_churn() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		mut state := &AppState{}
		app := vix.new(state)
		app.configure(workers: 1)
		state.loop = app.hub()!
		app.routes(fn [mut state] (mut r vix.Router) ! {
			r.get('/events', fn [mut state] (mut c vix.Ctx) ! {
				mut conn := c.detach()!
				mut events := attach(state.loop, conn, topics: ['news'], heartbeat: time.second)!
				events.send(vix.SSEEvent{
					data: 'welcome'
				})!
				state.stream = events
			})!
			r.post('/send', fn [state] (mut c vix.Ctx) ! {
				if !isnil(state.stream) {
					state.stream.send(vix.SSEEvent{
						data: 'sent'
					})!
				}
				c.resp.text('ok')
			})!
			r.get('/churn', fn (mut c vix.Ctx) ! {
				payload := 'x'.repeat(64 * 1024)
				c.resp.text('${payload.len}')
			})!
		})!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

// test_a_head_and_the_first_event_in_one_segment proves the reader keeps the
// bytes after the head: a handler writes a stream's head and its first event back
// to back, and the kernel may deliver them in one segment.
fn test_a_head_and_the_first_event_in_one_segment() ! {
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	pair.server.write_string('HTTP/1.1 200 OK\r\n\r\n' + 'data: welcome\n\n')!
	head := pair.reader.read_head()!
	assert head == 'HTTP/1.1 200 OK\r\n\r\n', 'expected only the head, got "${head}"'
	event := pair.reader.read_n(15)!
	assert event == 'data: welcome\n\n', 'expected the event that shared the head segment, got "${event}"'
}

fn test_head_events_and_heartbeat_on_an_injected_clock() ! {
	mut clock := &Clock{
		ns: 1_000_000_000
	}
	mut h := hub.new_pool(hub.HubOpts{
		workers: 1
		now:     fn [clock] () i64 {
			return clock.ns
		}
	})!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	mut events := attach(h, TestConn{
		conn: pair.server
	}, topics: ['news'], heartbeat: 100 * time.millisecond)!
	head := pair.reader.read_head()!
	assert head.starts_with('HTTP/1.1 200 OK'), 'expected a 200 head, got "${head}"'
	assert head.contains('Content-Type: text/event-stream'), 'wrong type in "${head}"'
	assert head.contains('Cache-Control: no-cache'), 'missing Cache-Control in "${head}"'
	assert head.contains('Connection: close'), 'missing Connection in "${head}"'
	assert !head.contains('Content-Length'), 'a stream must not announce a length: "${head}"'

	// A send before the loop ran is held by the sink and flushed by the attach,
	// so a handler can send without racing the registration.
	events.send(vix.SSEEvent{
		data: 'before'
	})!
	h.poll_once(10 * time.millisecond)!
	first := pair.reader.read_n(14)!
	assert first == 'data: before\n\n', 'expected the queued event, got "${first}"'

	events.send(vix.SSEEvent{
		id:    '1'
		event: 'tick'
		data:  'one\ntwo'
	})!
	h.poll_once(10 * time.millisecond)!
	second := pair.reader.read_n(39)!
	assert second == 'id: 1\nevent: tick\ndata: one\ndata: two\n\n', 'expected one multi-line event, got "${second}"'

	events.send(vix.SSEEvent{
		event: 'tick'
		data:  'three'
	})!
	h.poll_once(10 * time.millisecond)!
	third := pair.reader.read_n(25)!
	assert third == 'event: tick\ndata: three\n\n', 'expected the third event, got "${third}"'

	// The tick at 1100 sees the traffic since the attach and writes no comment.
	clock.ns = 1_100_000_000
	h.poll_once(10 * time.millisecond)!
	// Nothing went out since that tick, so the one at 1200 writes the comment.
	clock.ns = 1_200_000_000
	h.poll_once(10 * time.millisecond)!
	// A tick writes after the turn has already drained its wakes, so the bytes
	// leave on the next turn. That is one loop iteration, not a lost heartbeat.
	h.poll_once(10 * time.millisecond)!
	beat := pair.reader.read_n(3)!
	assert beat == ':\n\n', 'expected a heartbeat comment, got "${beat}"'
}

fn test_a_write_during_attach_does_not_overtake_pending() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	mut sink := &StreamSink{}
	big := 'a'.repeat(900 * 1024)
	sink.write(big.bytes())!
	client := h.attach(TestConn{
		conn: pair.server
	}, hub.Handler{})!
	mut done := chan bool{}
	spawn fn [mut sink] (done chan bool) {
		for isnil(sink.client) {
			time.sleep(time.microsecond)
		}
		sink.write('B'.bytes()) or {}
		done <- true
	}(done)
	sink.attach(client)!
	_ := <-done
	mut got := []u8{}
	for got.len < big.len + 1 {
		h.poll_once(time.millisecond) or {}
		if pair.reader.carry.len == 0 {
			pair.reader.fill() or { break }
		}
		got << pair.reader.carry
		pair.reader.carry = []u8{}
	}
	text := got.bytestr()
	assert text.len == big.len + 1, 'expected ${big.len + 1} bytes, got ${text.len}'
	assert text[..big.len] == big, 'expected the queued bytes first'
	assert text[big.len] == `B`, 'expected the concurrent write after the queue, got "${text[big.len]}""'
}

fn test_a_publish_reaches_a_subscribed_stream() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	attach(h, TestConn{
		conn: pair.server
	}, topics: ['news'])!
	pair.reader.read_head()!
	h.poll_once(10 * time.millisecond)!
	message := vix.SSEEvent{
		event: 'news'
		data:  'hi'
	}.encode()!
	h.publish('news', message.bytes())
	h.poll_once(10 * time.millisecond)!
	published := pair.reader.read_n(22)!
	assert published == 'event: news\ndata: hi\n\n', 'expected the published event, got "${published}"'
}

fn test_retry_is_the_first_field_of_the_stream() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	attach(h, TestConn{
		conn: pair.server
	}, retry: 3000)!
	pair.reader.read_head()!
	h.poll_once(10 * time.millisecond)!
	delay := pair.reader.read_n(13)!
	assert delay == 'retry: 3000\n\n', 'expected the retry field, got "${delay}"'
}

fn test_the_stream_stops_when_the_client_disconnects() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	mut events := attach(h, TestConn{
		conn: pair.server
	})!
	pair.reader.read_head()!
	h.poll_once(10 * time.millisecond)!
	pair.peer.close()!
	mut refused := false
	for _ in 0 .. 50 {
		h.poll_once(2 * time.millisecond)!
		events.send(vix.SSEEvent{
			data: 'x'
		}) or {
			refused = true
			break
		}
	}
	assert refused, 'a send after the client hung up still succeeded'
}

fn test_attach_refuses_a_head_it_cannot_build() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	conn := TestConn{
		conn: pair.server
	}
	attach(h, conn, status: 100) or {
		assert err.msg().contains('200..599'), 'expected a status error, got "${err.msg()}"'
		closed := peer_closed(mut pair.peer)
		assert closed, 'a refused stream must close the connection'
		return
	}
	assert false, 'a 1xx status must be refused'
}

fn test_attach_refuses_a_header_the_head_owns() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	conn := TestConn{
		conn: pair.server
	}
	attach(h, conn,
		headers: [
			vix.HeaderKV{
				key:   'Content-Length'
				value: '10'
			},
		]
	) or {
		assert err.msg().contains('Content-Length'), 'expected an owned-header error, got "${err.msg()}"'
		return
	}
	assert false, 'a Content-Length header must be refused'
}

fn test_attach_refuses_a_negative_retry() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	conn := TestConn{
		conn: pair.server
	}
	attach(h, conn, retry: -1) or {
		assert err.msg().contains('negative'), 'expected a retry error, got "${err.msg()}"'
		closed := peer_closed(mut pair.peer)
		assert closed, 'a refused stream must close the connection'
		return
	}
	assert false, 'a negative retry must be refused'
}

fn test_attach_refuses_a_connection_the_loop_cannot_watch() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	attach(h, test.MemoryConn{}) or {
		assert err.msg().contains('cannot be attached'), 'expected a connection error, got "${err.msg()}"'
		return
	}
	assert false, 'a connection without a descriptor must be refused'
}

fn test_send_is_safe_from_two_threads() ! {
	mut h := hub.new_pool(hub.HubOpts{ workers: 1 })!
	defer {
		h.close()
	}
	mut pair := tcp_pair()!
	defer {
		pair.close()
	}
	mut events := attach(h, TestConn{
		conn: pair.server
	})!
	pair.reader.read_head()!
	h.poll_once(10 * time.millisecond)!
	mut expected := []string{cap: 100}
	mut total := 0
	for t in 0 .. 2 {
		for i in 0 .. 50 {
			payload := 'data: t${t}-${i}'
			expected << payload
			total += payload.len + 2
		}
	}
	done := chan bool{cap: 2}
	for t in 0 .. 2 {
		spawn fn [events, t, done] () {
			for i in 0 .. 50 {
				events.send(vix.SSEEvent{
					data: 't${t}-${i}'
				}) or {}
			}
			done <- true
		}()
	}
	_ := <-done
	_ := <-done
	// The two threads only queued; one turn of the loop writes every byte they
	// left in the queue.
	h.poll_once(10 * time.millisecond)!
	mut got := []u8{cap: total}
	mut buf := []u8{len: 4096}
	pair.peer.set_read_timeout(2 * time.second)
	for got.len < total {
		n := pair.peer.read(mut buf)!
		if n == 0 {
			break
		}
		got << buf[..n]
	}
	assert got.len == total, 'expected ${total} bytes, got ${got.len}'
	mut written := []string{cap: 100}
	for chunk in got.bytestr().split('\n\n') {
		if chunk != '' {
			written << chunk
		}
	}
	expected.sort()
	written.sort()
	assert written.len == expected.len, 'expected ${expected.len} whole events, got ${written.len}'
	for i, event in expected {
		assert written[i] == event, 'event ${i}: expected "${event}", got "${written[i]}"'
	}
}

// AppState is the application state of the route test. The stream is kept there
// so the test can send from the HTTP side, which is what a real application does.
@[heap]
struct AppState {
mut:
	loop   &hub.Pool = unsafe { nil }
	stream &Stream   = unsafe { nil }
}

fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn run_server(app &vix.App, addr string, done chan string) {
	mut message := ''
	app.run(http1.new(listen: socket_server.listen_for_test(addr))) or { message = err.msg() }
	done <- message
}

fn wait_listening(addr string, done chan string) !bool {
	for _ in 0 .. 200 {
		mut message := ''
		if done.try_pop(mut message) == .success {
			// The server reports why it stopped; a refusal to start is not a busy
			// port, and saying so would hide it.
			return error('the server stopped: ${message}')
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

// start_sse builds the application the way an application does: the loop is
// created before the routes and a handler reads it from the state.
fn start_sse() !(&vix.App, string, chan string) {
	for _ in 0 .. 5 {
		mut state := &AppState{}
		app := vix.new(state)
		state.loop = app.hub()!
		app.routes(fn [state] (mut r vix.Router) ! {
			r.get('/events', fn [state] (mut c vix.Ctx) ! {
				mut conn := c.detach()!
				mut events := attach(state.loop, conn, topics: ['news'], heartbeat: time.second)!
				events.send(vix.SSEEvent{
					data: 'welcome'
				})!
			})!
			r.post('/publish', fn [state] (mut c vix.Ctx) ! {
				body := c.req.body_str()!
				message := vix.SSEEvent{
					data: body
				}.encode()!
				state.loop.publish('news', message.bytes())
				c.resp.text('ok')
			})!
		})!
		addr := free_addr()!
		mut done := chan string{}
		spawn run_server(app, addr, done)
		if wait_listening(addr, done)! {
			return app, addr, done
		}
	}
	return error('could not bind a free port after 5 attempts')
}

fn test_a_route_detaches_into_a_stream() {
	app, addr, done := start_sse()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	mut reader := Reader{
		conn: conn
	}
	head := reader.read_head()!
	assert head.starts_with('HTTP/1.1 200 OK'), 'expected a 200 head, got "${head}"'
	assert head.contains('Content-Type: text/event-stream'), 'wrong type in "${head}"'
	welcome := reader.read_n(15)!
	assert welcome == 'data: welcome\n\n', 'expected the greeting, got "${welcome}"'

	mut client := net.dial_tcp(addr)!
	client.set_read_timeout(2 * time.second)
	client.write_string('POST /publish HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi')!
	mut client_reader := Reader{
		conn: client
	}
	answer := client_reader.read_head()!
	assert answer.starts_with('HTTP/1.1 200'), 'expected the publish to answer 200, got "${answer}"'
	client.close()!
	event := reader.read_n(10)!
	assert event == 'data: hi\n\n', 'expected the published event, got "${event}"'
	conn.close()!
}

// test_a_stream_survives_the_request_that_opened_it churns the worker's request
// memory after the detach, then sends through the handle: the stream outlives
// the request that created it.
fn test_a_stream_survives_the_request_that_opened_it() {
	app, addr, done := start_sse_churn()!
	defer {
		app.stop() or {}
		_ := <-done
	}
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(2 * time.second)
	conn.write_string('GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n')!
	mut reader := Reader{
		conn: conn
	}
	head := reader.read_head()!
	assert head.starts_with('HTTP/1.1 200 OK'), 'expected a 200 head, got "${head}"'
	welcome := reader.read_n(15)!
	assert welcome == 'data: welcome\n\n', 'expected the greeting, got "${welcome}"'
	for _ in 0 .. 20 {
		mut churn := net.dial_tcp(addr)!
		churn.write_string('GET /churn HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')!
		mut churn_reader := Reader{
			conn: churn
		}
		churn_reader.read_head()!
		churn.close()!
	}
	mut client := net.dial_tcp(addr)!
	client.set_read_timeout(2 * time.second)
	client.write_string('POST /send HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')!
	mut client_reader := Reader{
		conn: client
	}
	answer := client_reader.read_head()!
	assert answer.starts_with('HTTP/1.1 200'), 'expected the send to answer 200, got "${answer}"'
	client.close()!
	event := reader.read_n(12)!
	assert event == 'data: sent\n\n', 'expected the sent event, got "${event}"'
	conn.close()!
}
