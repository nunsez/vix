module main

import vix
import vix.http1
import vix.socket_server
import vix.hub

// This example is a small binary protocol on top of the hub. Every frame is a
// big-endian `u32` length followed by the payload; the payload's first byte is the
// opcode:
//
//	0x01 ECHO  -> the same frame back, payload included
//	0x02 PING  -> 0x02, an empty payload
//
// Any other opcode closes the connection. So does a declared length of zero, one
// over `max_frame`, and a connection that keeps the loop waiting for a frame it
// never finishes: the hub is byte-oriented and knows nothing about frames, so the
// protocol is where a message is bounded.
const op_echo = u8(0x01)
const op_ping = u8(0x02)

// frame_head is the four bytes of a frame's length field.
const frame_head = 4

// max_frame bounds the payload of one frame, opcode included.
const max_frame = 65536

// State is the application state: the loop a connection is attached to.
@[heap]
struct State {
mut:
	loop &hub.Pool = unsafe { nil }
}

// FrameDecoder is one connection's state: the bytes of a frame that has not
// arrived yet. The hub hands `on_data` a borrowed slice of the read buffer, so a
// partial frame has to be copied.
struct FrameDecoder {
mut:
	pending []u8
}

// be32 reads the big-endian length field.
fn be32(b []u8) int {
	return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3])
}

// frame encodes one frame: the length of the payload, then the payload.
fn frame(payload []u8) []u8 {
	mut out := []u8{cap: frame_head + payload.len}
	n := payload.len
	out << u8(n >> 24)
	out << u8(n >> 16)
	out << u8(n >> 8)
	out << u8(n)
	out << payload
	return out
}

// feed appends what the loop read and returns every complete payload, opcode
// first. A frame split across two reads stays in `pending` until its last byte
// arrives; a length outside 1..max_frame is an error, and the caller closes the
// connection.
fn (mut f FrameDecoder) feed(data []u8) ![][]u8 {
	f.pending << data
	mut frames := [][]u8{}
	mut offset := 0
	for f.pending.len - offset >= frame_head {
		length := be32(f.pending[offset..offset + frame_head])
		if length < 1 || length > max_frame {
			return error('frame length ${length} is out of range')
		}
		if f.pending.len - offset - frame_head < length {
			break
		}
		start := offset + frame_head
		frames << f.pending[start..start + length]
		offset = start + length
	}
	if offset > 0 {
		f.pending = f.pending[offset..].clone()
	}
	return frames
}

// switch_head is the response a full hijack writes itself: the adapter sends
// nothing for a detached connection, so the protocol owns the status line and the
// headers (D133). A client waits for it before its first command, because the
// bytes the transport has already read belong to the HTTP request and do not
// survive the detach.
fn switch_head() []u8 {
	mut head := []u8{cap: 96}
	head << 'HTTP/1.1 101 Switching Protocols\r\n'.bytes()
	head << '${vix.HeaderName.upgrade.str()}: vix-frame\r\n'.bytes()
	head << '${vix.HeaderName.connection.str()}: Upgrade\r\n'.bytes()
	head << '\r\n'.bytes()
	return head
}

// answer runs one frame and writes its reply. It returns true for an opcode the
// protocol does not know, and the caller closes the connection. The close is a
// handshake that waits for the peer's close, bounded by `close_timeout` (D137), so
// a peer that never answers holds the loop for that long.
fn answer(mut c hub.Client, payload []u8) !bool {
	match payload[0] {
		op_echo {
			c.write(frame(payload))!
			return false
		}
		op_ping {
			c.write(frame([op_ping]))!
			return false
		}
		else {
			return true
		}
	}
}

// frame_handler detaches the request's connection and attaches it to the hub, so
// the worker is free as soon as the handler returns.
fn frame_handler(state &State) vix.Handler {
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
			decoder := &FrameDecoder{}
			// The attach runs on the loop thread: the caller is a request worker and
			// the hub's state belongs to the loop, so it is posted (D144).
			state.loop.post(fn [decoder, hub_conn] (mut h hub.Hub) {
				h.attach(hub_conn, hub.Handler{
					on_data: fn [decoder] (mut c hub.Client, data []u8) {
						payloads := decoder.feed(data) or {
							c.close()
							return
						}
						for payload in payloads {
							if answer(mut c, payload) or { true } {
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
			c.resp.text('vix frame protocol: u32 big-endian length, then opcode 0x01 echo / 0x02 ping')
		})!
		r.get('/frame', frame_handler(state))!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
