module main

import vix
import vix.http1
import vix.socket_server

// State is the application state. This example keeps none.
@[heap]
struct State {}

fn hello(mut c vix.Ctx) ! {
	c.resp.text('hello from vix')
}

// build returns the application the binary serves, so a test drives the same route.
fn build() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
