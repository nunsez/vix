module main

import os
import vix
import vix.http1
import vix.socket_server
import vix.plugin.assets

// State is the application state. This example keeps none.
@[heap]
struct State {}

// build returns the application with its routes, so a test can drive the same
// application the binary serves. `root` is the directory the assets live in.
//
// The mount registers `GET` and `HEAD` on `/assets/{*path}`; a request outside the
// prefix never reaches it, and a miss is the mount's 404. The router owns the
// matching, so no middleware sits in front of the routes.
//
// The `/` route answers with a `vix.File` body, which the adapter sends with
// sendfile and ranges on its own, and carries the validators a cache needs.
fn build(root string) !&vix.App {
	app := vix.new(&State{})
	app.routes(fn [root] (mut r vix.Router) ! {
		assets.mount(mut r, '/assets', root: root, max_age: 3600)!
		r.get('/', fn [root] (mut c vix.Ctx) ! {
			index := os.join_path(root, 'index.html')
			c.resp.file(index)
			c.resp.set_header(.cache_control, 'max-age=60')!
		})!
	})!
	return app
}

fn main() {
	// `@DIR` is resolved at compile time, so the binary finds its assets wherever
	// it is started from.
	app := build(@DIR + '/public')!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
