module main

import time
import vix
import vix.http1
import vix.socket_server
import vix.hub
import vix.plugin.sse

// topic is the hub topic every stream joins. A publish fans out to every
// subscriber from any thread, so one call reaches every open page.
const topic = 'news'

// page is the browser side: `EventSource` reconnects on its own and every event
// the server sends arrives as one message.
const page = r'<!doctype html>
<meta charset="utf-8">
<title>vix sse</title>
<pre id="log"></pre>
<script>
const events = new EventSource("/events")
events.onmessage = (e) => {
	document.getElementById("log").textContent += e.data + "\n"
}
</script>
'

// State is the application state: the hub loop a stream is attached to. A
// handler reads it from `c.app[State]()`, the same way a controller reads its
// dependencies.
@[heap]
struct State {
mut:
	loop &hub.Pool = unsafe { nil }
}

// build returns the application with its routes, and the state the handlers
// read. The hub loop is created here, before any route can run, so a handler can
// never attach to a nil loop.
//
// `/events` detaches the connection from the adapter and hands it to the hub:
// the worker is free as soon as the handler returns, and the stream outlives the
// request. `/publish` encodes one event and publishes it to the topic, which is
// one call no matter how many pages are open.
fn build() !(&vix.App, &State) {
	mut state := &State{}
	app := vix.new(state)
	state.loop = app.hub()!
	app.routes(fn [state] (mut r vix.Router) ! {
		r.get('/', fn (mut c vix.Ctx) ! {
			c.resp.html(page)
		})!
		r.get('/events', fn [state] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			mut events := sse.attach(state.loop, conn, topics: [topic], heartbeat: 15 * time.second)!
			events.send(vix.SSEEvent{
				event: 'hello'
				data:  'connected'
			})!
		})!
		r.post('/publish', fn [state] (mut c vix.Ctx) ! {
			body := c.req.body_str()!
			message := vix.SSEEvent{
				data: body
			}.encode()!
			state.loop.publish(topic, message.bytes())
			c.resp.text('published ${message.len} bytes')
		})!
	})!
	return app, state
}

fn main() {
	app, _ := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
