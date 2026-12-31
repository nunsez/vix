module main

import json2
import sync
import vix
import vix.http1
import vix.socket_server
import vix.hub
import vix.plugin.ws

// This example is a chat room on the transport vix already ships: `plugin/ws` for
// the framing and `Hub.publish` for the fan-out. It is deliberately not a
// framework package. The envelope, the event names and the presence registry are
// one application's choices, and a framework that froze them would be freezing a
// wire protocol it does not own.
//
// A client connects to `/chat/<room>`, sends `{"event":"join","nick":"alice"}` and
// from then on every message it sends as `{"event":"msg","text":"hi"}` reaches
// every member of the room, itself included.
//
// The registry is what the hub cannot give: the hub knows which connection
// subscribed to which topic, not who the member is. Presence is that mapping plus
// a broadcast on every change, and it is a dozen lines because it is not a
// framework feature.

// rooms are the rooms this application serves. A path naming any other room is
// refused after the handshake with an application close code, because a browser's
// WebSocket API cannot see an HTTP status: a 404 before the upgrade looks like a
// network failure to the client.
const rooms = ['lobby', 'general']

// close_unknown_room is the code a refused join is closed with. Codes from 4000 to
// 4999 are the application's; 1000–2999 belong to the protocol and 3000–3999 to
// the library (RFC 6455 7.4.2).
const close_unknown_room = 4030

// close_not_text is the code a binary frame is closed with. RFC 6455 7.4.1 has no
// code for "this protocol is text only", so the application's range carries it.
const close_not_text = 4031

// InEvent is one message a client sends. `join` carries the member's name in
// `nick`; `msg` carries the text. The envelope is flat so that a receiver reads
// `event` first and needs no second decode.
struct InEvent {
	event string
	nick  string
	text  string
}

// OutEvent is one message the room broadcasts. `presence` and `left` carry
// `online`, the number of members in the room after the change.
struct OutEvent {
	event  string
	nick   string
	text   string
	online int
}

// Member is one connection's place in a room.
struct Member {
	room string
	nick string
}

// Rooms is the application's presence registry: which connection is in which room
// under which name. Delivery is the hub's business — a member is subscribed to its
// room's topic — so this is only what the hub cannot know.
//
// The mutex is not decoration. Every WebSocket callback runs on the hub's loop
// thread, but an HTTP route may read the same registry, and the loop is one
// goroutine only for as long as the application keeps one hub.
struct Rooms {
mut:
	mu      sync.Mutex
	members map[u64]Member
}

// join records a connection in a room and returns the number of members after the
// change and whether the connection was new. A second `join` on one connection is
// not a second member.
fn (mut r Rooms) join(id u64, room string, nick string) (int, bool) {
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	if id in r.members {
		return r.count_locked(room), false
	}
	r.members[id] = Member{
		room: room
		nick: nick
	}
	return r.count_locked(room), true
}

// leave removes a connection and returns its member, if it had one, and the number
// of members left in its room. A connection that never joined is not an error: it
// closes like any other.
fn (mut r Rooms) leave(id u64) (Member, int) {
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	m := r.members[id] or { return Member{}, 0 }
	r.members.delete(id)
	return m, r.count_locked(m.room)
}

// get returns the member of a connection, or none when it never joined.
fn (mut r Rooms) get(id u64) ?Member {
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	return r.members[id] or { none }
}

// count_locked counts the members of a room. The caller holds `mu`.
fn (r &Rooms) count_locked(room string) int {
	mut n := 0
	for _, m in r.members {
		if m.room == room {
			n++
		}
	}
	return n
}

// State is the application state. The HTTP routes and the WebSocket callbacks
// share it: HTTP runs on an adapter worker, WebSocket on the hub loop.
struct State {
mut:
	// loop is the hub a connection is attached to. It is set once, before `run`
	// starts serving, so a handler can never attach to a nil loop.
	loop  &hub.Pool = unsafe { nil }
	rooms &Rooms    = unsafe { nil }
}

// broadcast serializes one event and publishes it to the room. `ws.broadcast`
// frames the message before publishing, because the hub is byte-oriented: the
// bytes it fans out reach a subscriber's queue without passing the plugin, so a
// subscriber of a topic would receive a payload and not a message. It is safe from
// any thread, so a route handler can broadcast as well as a callback.
fn (s &State) broadcast(room string, event OutEvent) {
	ws.broadcast(s.loop, room, json2.encode(event))
}

// reply answers one connection and no one else, for a mistake that is not the
// room's business.
fn reply(mut w ws.Ws, text string) {
	w.write_text(json2.encode(OutEvent{
		event: 'error'
		text:  text
	})) or {}
}

// chat_handler returns the route handler for `/chat/{room}`. The room is resolved
// per request and captured by the callbacks, which is why the `WsHandler` is built
// inside the handler and not at registration.
fn chat_handler(state &State) vix.Handler {
	return fn [state] (mut c vix.Ctx) ! {
		room := c.req.param('room')
		handler := ws.new_on(state.loop,
			on_open:    fn [room] (mut w ws.Ws) {
				if room !in rooms {
					w.close(close_unknown_room, 'unknown room') or {}
				}
			}
			on_message: fn [state, room] (mut w ws.Ws, msg ws.WsMessage) {
				if !msg.text {
					w.close(close_not_text, 'text frames only') or {}
					return
				}
				event := json2.decode[InEvent](msg.data.bytestr()) or {
					reply(mut w, 'malformed message')
					return
				}
				match event.event {
					'join' {
						if event.nick == '' {
							reply(mut w, 'join needs a nick')
							return
						}
						online, added := state.rooms.join(w.client.id, room, event.nick)
						if !added {
							reply(mut w, 'already joined')
							return
						}
						// Subscribe before the broadcast, so the member that just
						// joined sees its own presence line like everyone else.
						w.client.subscribe(room) or {}
						state.broadcast(room, OutEvent{
							event:  'presence'
							nick:   event.nick
							online: online
						})
					}
					'msg' {
						member := state.rooms.get(w.client.id) or {
							reply(mut w, 'join first')
							return
						}
						state.broadcast(room, OutEvent{
							event: 'msg'
							nick:  member.nick
							text:  event.text
						})
					}
					else {
						reply(mut w, 'unknown event: ${event.event}')
					}
				}
			}
			on_close:   fn [state] (mut w ws.Ws) {
				// A dropped socket arrives here too: the hub ends the connection
				// whatever ended it, so a member that sends no `leave` still goes
				// offline. That is the invariant a presence registry exists for.
				if isnil(w.client) {
					return
				}
				member, online := state.rooms.leave(w.client.id)
				if member.nick == '' {
					return
				}
				state.broadcast(member.room, OutEvent{
					event:  'left'
					nick:   member.nick
					online: online
				})
			}
		)
		handler(mut c)!
	}
}

// page is a browser client for the example. It joins `lobby` and names the member
// from `?nick=`, so the demo needs no login; a room of its own is one URL away.
const page = r'<!doctype html>
<meta charset="utf-8">
<title>vix chat</title>
<form id="form"><input id="text" autocomplete="off" placeholder="message"><button>send</button></form>
<pre id="log"></pre>
<script>
const log = (s) => document.getElementById("log").textContent += s + "\n"
const nick = new URLSearchParams(location.search).get("nick") || "guest"
const ws = new WebSocket(`ws://${location.host}/chat/lobby`)
ws.onopen = () => ws.send(JSON.stringify({ event: "join", nick }))
ws.onmessage = (e) => log(e.data)
document.getElementById("form").onsubmit = (e) => {
	e.preventDefault()
	ws.send(JSON.stringify({ event: "msg", text: document.getElementById("text").value }))
	document.getElementById("text").value = ""
}
</script>
'

// build returns the application with its routes, so a test drives the same routes
// the binary serves.
fn build() !&vix.App {
	mut state := &State{
		rooms: &Rooms{
			members: map[u64]Member{}
		}
	}
	mut app := vix.new(state)
	state.loop = app.hub()!
	app.routes(fn [state] (mut r vix.Router) ! {
		r.get('/', fn (mut c vix.Ctx) ! {
			c.resp.html(page)
		})!
		r.get('/chat/{room}', chat_handler(state))!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
