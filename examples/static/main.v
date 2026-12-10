module main

import os
import vix
import vix.adapter.fast
import vix.middleware.staticfiles

// State is the application state. This example keeps none.
@[heap]
struct State {}

// build returns the application with its middleware and routes, so a test can
// drive the same application the binary serves. `root` is the directory the
// assets live in.
//
// The mount answers every request under `/assets` from `root` and falls through
// for anything else, so it needs no route behind it: a miss reaches the router
// and becomes its 404. It is installed with `App.use`, before the dispatcher, so
// it also answers a request that matches no route.
//
// The `/` route answers with a `vix.File` body, which the adapter sends with
// sendfile and ranges on its own, and carries the validators a cache needs.
fn build(root string) !&vix.App {
	app := vix.new(&State{})
	app.use(staticfiles.serve(root: root, prefix: '/assets', max_age: 3600)!)
	app.routes(fn [root] (mut r vix.Router) ! {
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
	app.listen('127.0.0.1:8080')
	app.run(fast.new()) or { panic(err.msg()) }
}
