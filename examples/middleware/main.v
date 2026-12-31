module main

import acme.middleware
import vix
import vix.http1
import vix.socket_server

// State is the application state. This example keeps none: the counter lives in
// the middleware that owns it.
@[heap]
struct State {}

// count answers with the number of requests the counter middleware has seen.
fn count(counter &middleware.Counter) vix.Handler {
	return fn [counter] (mut c vix.Ctx) ! {
		c.resp.text('${counter.count()}')
	}
}

// build returns the application with the same middleware installed at all four
// levels. `GET /api/count` passes through every one of them, so its `X-Trace`
// header reads `global, pipeline, group, route` in that order.
fn build() !&vix.App {
	app := vix.new(&State{})
	counter := middleware.new_counter()
	// Level 1: the global chain, around the whole dispatch. It sees a 404 too.
	app.use(middleware.tag('global'))
	app.routes(fn [counter] (mut r vix.Router) ! {
		// Level 2: a named pipeline, attached to a group with `g.pipe`.
		r.pipeline('api', [middleware.tag('pipeline'), counter.middleware()])!
		// Level 3: group middleware, for every route of the group.
		r.group('/api', fn [counter] (mut g vix.Group) ! {
			g.pipe('api')!
			g.use(middleware.tag('group'))
			// Level 4: route middleware, for one registration.
			g.get('/count', count(counter), middleware: [middleware.tag('route')])!
		})!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
