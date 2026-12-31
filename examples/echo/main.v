module main

import vix
import vix.http1
import vix.socket_server
import vix.hub

// This example is a protocol of its own on top of the hub: no plugin, no
// WebSocket framing, just `Hub.attach` and a few hundred bytes of parsing. It is
// the byte-level contract of D137 exercised by something other than ws and sse.
//
//	PING          -> PONG
//	ECHO <text>   -> <text>
//	QUIT          -> bye, and the server closes the connection
//
// Anything else answers `ERR unknown command`. A line over `max_line` bytes closes
// the connection: the hub is byte-oriented and bounds the queued output, not the
// message a protocol reassembles, so the protocol is the only place a line can be
// bounded.
const usage = 'vix line protocol: PING | ECHO <text> | QUIT'

// max_line bounds one command, terminator included.
const max_line = 4096

// State is the application state: the loop a connection is attached to. It is set
// once, before `run`, so a handler can never attach to a nil loop.
@[heap]
struct State {
mut:
	loop &hub.Pool = unsafe { nil }
}

// LineDecoder is one connection's state: the bytes of a line that has not ended
// yet. The hub hands `on_data` a borrowed slice of the connection's read buffer,
// valid only for the call, so a partial line has to be copied.
struct LineDecoder {
mut:
	pending []u8
}

// feed appends what the loop read and returns every complete line without its
// terminator. `\r\n` and `\n` both end a line, because a client that speaks a line
// protocol usually sends `\r\n` without thinking about it.
fn (mut l LineDecoder) feed(data []u8) ![]string {
	mut lines := []string{}
	mut start := 0
	for i, b in data {
		if b != `\n` {
			continue
		}
		mut line := ''
		if l.pending.len == 0 {
			line = data[start..i].bytestr()
		} else {
			l.pending << data[start..i]
			line = l.pending.bytestr()
			l.pending.clear()
		}
		// A `\r\n` split across two reads leaves the `\r` in the buffer, and the
		// first half of it arrived without a line end to strip it.
		if line.ends_with('\r') {
			line = line[..line.len - 1]
		}
		lines << line
		start = i + 1
	}
	if start < data.len {
		l.pending << data[start..]
		if l.pending.len > max_line {
			return error('line longer than ${max_line} bytes')
		}
	}
	return lines
}

// switch_head is the response a full hijack writes itself: the adapter sends
// nothing for a detached connection, so the protocol owns the status line and the
// headers (D133). A client waits for it before its first command, because the
// bytes the transport has already read belong to the HTTP request and do not
// survive the detach.
fn switch_head() []u8 {
	mut head := []u8{cap: 96}
	head << 'HTTP/1.1 101 Switching Protocols\r\n'.bytes()
	head << '${vix.HeaderName.upgrade.str()}: line\r\n'.bytes()
	head << '${vix.HeaderName.connection.str()}: Upgrade\r\n'.bytes()
	head << '\r\n'.bytes()
	return head
}

// answer runs one command and writes its reply. It returns true when the session
// ends, and the caller closes the connection: the hub flushes the queue before it
// shuts the writing side down, so `bye` still reaches the peer. The close is a
// handshake that waits for the peer's close, bounded by `close_timeout` (D137), so
// a peer that never answers holds the loop for that long.
fn answer(mut c hub.Client, command string) !bool {
	if command == 'PING' {
		c.write_string('PONG\n')!
		return false
	}
	if command == 'QUIT' {
		c.write_string('bye\n')!
		return true
	}
	if command.starts_with('ECHO ') {
		c.write_string(command.all_after('ECHO ') + '\n')!
		return false
	}
	c.write_string('ERR unknown command\n')!
	return false
}

// echo_handler detaches the request's connection and attaches it to the hub, so
// the worker is free as soon as the handler returns and the protocol runs on the
// loop.
fn echo_handler(state &State) vix.Handler {
	return fn [state] (mut c vix.Ctx) ! {
		mut conn := c.detach()!
		conn.write(switch_head()) or {
			conn.close() or {}
			return
		}
		if conn is hub.Conn {
			hub_conn := conn as hub.Conn
			// The loop owns the connection until it closes, and `detach` above put
			// this handler on the ordinary heap, so the decoder outlives the request.
			decoder := &LineDecoder{}
			// The attach runs on the loop thread: the caller is a request worker and
			// the hub's state belongs to the loop, so it is posted rather than
			// attached here (D144).
			state.loop.post(fn [decoder, hub_conn] (mut h hub.Hub) {
				h.attach(hub_conn, hub.Handler{
					on_open: fn (mut c hub.Client) {
						c.write_string(usage + '\n') or {}
					}
					on_data: fn [decoder] (mut c hub.Client, data []u8) {
						lines := decoder.feed(data) or {
							c.close()
							return
						}
						for command in lines {
							if answer(mut c, command) or { true } {
								c.close()
								return
							}
						}
					}
				}) or {}
			})
		} else {
			conn.close() or {}
		}
	}
}

// build returns the application with its routes, so a test drives the same routes
// the binary serves.
fn build() !&vix.App {
	mut state := &State{}
	mut app := vix.new(state)
	state.loop = app.hub()!
	app.routes(fn [state] (mut r vix.Router) ! {
		r.get('/', fn (mut c vix.Ctx) ! {
			c.resp.text(usage)
		})!
		r.get('/echo', echo_handler(state))!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
