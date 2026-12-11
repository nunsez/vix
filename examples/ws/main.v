module main

import sync.stdatomic
import vix
import vix.adapter.fast
import vix.hub
import vix.plugin.ws

// State is the application state. The HTTP handlers and the WebSocket callbacks
// share it: HTTP runs on an adapter worker, WebSocket on the hub loop, so the
// counters are atomic and the struct is heap-allocated.
@[heap]
struct State {
mut:
	online u64
	hits   u64
}

// joined registers a connection and returns how many are online now.
fn (s &State) joined() int {
	return int(stdatomic.add_u64(&s.online, 1))
}

// left unregisters a connection.
fn (s &State) left() {
	stdatomic.sub_u64(&s.online, 1)
}

// hit counts a message and returns the new total.
fn (s &State) hit() int {
	return int(stdatomic.add_u64(&s.hits, 1))
}

// snapshot reads both counters for the HTTP route.
fn (s &State) snapshot() (int, int) {
	return int(stdatomic.load_u64(&s.online)), int(stdatomic.load_u64(&s.hits))
}

const page = r'<!doctype html>
<meta charset="utf-8">
<title>vix ws</title>
<pre id="log"></pre>
<script>
const ws = new WebSocket(`ws://${location.host}/ws`)
ws.onmessage = (e) => {
	document.getElementById("log").textContent += e.data + "\n"
}
</script>
'

// ws_handler captures the application state, because a WebSocket callback has no
// `Ctx`: the context belongs to the request and is gone once the handler detaches
// the connection. `Ws` carries the handshake request (`Ws.request`) but not the
// application, so everything a callback needs is captured here — the state, and
// `app` itself if a callback needs `url_for` or the options.
fn ws_handler(loop &hub.Hub, state &State) vix.Handler {
	return ws.new(loop, ws.WsHandler{
		on_open:    fn [state] (mut w ws.Ws) {
			w.write_text('welcome, ${state.joined()} online') or {}
		}
		on_message: fn [state] (mut w ws.Ws, msg ws.WsMessage) {
			if msg.text {
				w.write_text('echo #${state.hit()}: ${msg.data.bytestr()}') or {}
			} else {
				w.write_binary(msg.data) or {}
			}
		}
		on_close:   fn [state] (mut w ws.Ws) {
			state.left()
		}
	})
}

fn main() {
	state := &State{}
	mut app := vix.new(state)
	loop := app.hub(hub.HubOpts{})!
	app.routes(fn [loop, state] (mut r vix.Router) ! {
		r.get('/ws', ws_handler(loop, state))!
		r.get('/', fn (mut c vix.Ctx) ! {
			c.resp.html(page)
		})!
		r.get('/stats', fn (mut c vix.Ctx) ! {
			// The same state pointer the WebSocket callbacks captured.
			online, hits := c.app[State]().snapshot()
			c.resp.text('online: ${online}, hits: ${hits}')
		})!
	})!
	app.listen('127.0.0.1:8080')
	app.run(fast.new())!
}
