module main

// The `async` profile: `GET /delay/{ms}` answers 200 after `ms` milliseconds, on
// 32 000 connections that each keep one request in flight. The answer is what the
// profile measures — every held connection is one pending timer the server has to
// carry — so the request must not hold a worker while it waits.
//
// A handler cannot answer later, so it hands the connection to the hub instead:
// the handler detaches the socket, the loop takes it over and this file speaks the
// little of HTTP/1.1 the profile needs — a request line, `Content-Length`, and
// keep-alive. The timer is `Hub.add_timer`, so a waiting request costs a heap entry
// and no thread.
//
//	GET /delay/10 HTTP/1.1
//	Host: localhost:8080
//
// The first request is the one the handler was called for; every later one arrives
// on the loop. `-p 1` in the profile means one request in flight per connection, so
// a connection holds at most one pending request at a time, and the queue below is
// what keeps a client that pipelines anyway in order.
import strconv
import vix
import vix.hub

// max_delay_ms bounds the wait a request may ask for, so a typo cannot pin a
// connection to the loop for a minute.
const max_delay_ms = 60_000

// delay_answer builds the HTTP response with the requested delay as its body,
// so every request is answered from its own path rather than a fixed body.
fn delay_answer(ms int) string {
	body := ms.str()
	return 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ${body.len}\r\n\r\n${body}'
}

// DelaySession is one connection on the loop: the bytes of a request that has not
// arrived whole, the delays of the requests that are waiting, and whether a timer
// is already armed for the first of them.
struct DelaySession {
mut:
	client &hub.Client = unsafe { nil }
	buf    []u8
	queue  []int
	armed  bool
}

// delay_route is the handler: it checks the delay, hands the socket to the loop and
// returns, so the worker is free while the timer runs.
fn delay_route(state &State) vix.Handler {
	return fn [state] (mut c vix.Ctx) ! {
		ms := int(c.req.param_i32('ms') or {
			c.resp.status(400)
			c.resp.text('the delay is not an integer')
			return
		})
		if ms < 0 || ms > max_delay_ms {
			c.resp.status(400)
			c.resp.text('the delay is out of range')
			return
		}
		mut conn := c.detach()!
		if conn is hub.Conn {
			hub_conn := conn as hub.Conn
			mut st := unsafe { &State(state) }
			// The closure is queued on the loop, so it outlives this request: the
			// detach above put this handler on the ordinary heap, so the loop runs it
			// with this request's captures and not the next one's.
			state.loop.post(fn [mut st, hub_conn, ms] (mut h hub.Hub) {
				st.attach_delay(mut h, hub_conn, ms)
			})
		} else {
			// A transport whose connection is not a hub connection cannot be
			// handed over, so the request is answered now rather than dropped.
			conn.write(delay_answer(ms).bytes()) or {}
			conn.close() or {}
		}
	}
}

// attach_delay takes the connection on the loop thread. The first request is
// already parsed — it is the one the handler answered for — so its delay goes
// straight into the queue.
fn (mut s State) attach_delay(mut h hub.Hub, conn hub.Conn, ms int) {
	client := h.attach(conn, hub.Handler{
		on_data:  fn [mut s] (mut cl hub.Client, data []u8) {
			s.on_delay_data(mut cl, data)
		}
		on_close: fn [mut s] (mut cl hub.Client) {
			s.sessions.delete(cl.id)
		}
	}) or { return }
	s.sessions[client.id] = &DelaySession{
		client: client
		queue:  [ms]
		armed:  true
	}
	h.add_timer(client.id, h.now() + ms, delay_fire)
}

// on_delay_data queues every request the loop read and arms one timer for the
// first of them.
fn (mut s State) on_delay_data(mut cl hub.Client, data []u8) {
	mut sess := s.sessions[cl.id] or { return }
	sess.feed(data) or {
		cl.close()
		return
	}
	if sess.armed || sess.queue.len == 0 {
		return
	}
	sess.armed = true
	mut loop := s.loop
	loop.add_timer(cl.id, loop.now() + sess.queue[0], delay_fire)
}

// delay_fire answers the oldest pending request and, if another is queued, arms
// the timer for it.
fn delay_fire(mut h hub.Hub, id u64) {
	state := unsafe { &State(h.user_data()) }
	state.fire_delay(mut h, id)
}

fn (mut s State) fire_delay(mut h hub.Hub, id u64) {
	mut sess := s.sessions[id] or { return }
	sess.armed = false
	if sess.queue.len == 0 {
		return
	}
	ms := sess.queue[0]
	sess.queue.delete(0)
	sess.client.write(delay_answer(ms).bytes()) or {
		sess.client.close()
		return
	}
	if sess.queue.len > 0 {
		sess.armed = true
		h.add_timer(id, h.now() + sess.queue[0], delay_fire)
	}
}

// feed parses every whole request in the session's buffer and queues its delay.
// The bytes of a request that has not arrived whole stay where they are.
fn (mut s DelaySession) feed(data []u8) ! {
	s.buf << data
	for {
		end := head_end(s.buf) or { break }
		ms := request_delay(s.buf[..end])!
		s.buf.delete_many(0, end)
		s.queue << ms
	}
}

// head_end returns how many bytes of `buf` one request's head occupies, or none
// while the head is still incomplete.
fn head_end(buf []u8) ?int {
	if buf.len < 4 {
		return none
	}
	for i in 0 .. buf.len - 3 {
		if buf[i] == `\r` && buf[i + 1] == `\n` && buf[i + 2] == `\r` && buf[i + 3] == `\n` {
			return i + 4
		}
	}
	return none
}

// request_delay reads the delay out of `GET /delay/<ms> HTTP/1.1`.
fn request_delay(head []u8) !int {
	line := head.bytestr().all_before('\r\n')
	if !line.starts_with('GET /delay/') {
		return error('unexpected request line: ${line}')
	}
	ms := strconv.parse_int(line.all_after('GET /delay/').all_before(' '), 10, 32) or {
		return error('the delay is not an integer: ${line}')
	}
	if ms < 0 || ms > max_delay_ms {
		return error('the delay is out of range: ${ms}')
	}
	return ms
}
