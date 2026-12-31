module main

import posts
import time
import users
import vix
import vix.http1
import vix.socket_server

// State is the application state: what a handler reaches through
// `c.app[State]()`. It is a field of the user's struct, not a global.
@[heap]
struct State {
	started string
}

// Index is the body of the root route: the links of the application, built from
// the route names instead of written by hand.
struct Index {
	started string
	users   string
	user    string
	posts   string
}

// set_version is a `before` hook, installed as the `api` pipeline, so every route
// of every group that pipes `api` carries the header without repeating the name.
fn set_version(mut c vix.Ctx) ! {
	c.resp.append_header_custom('X-Api-Version', '1') or {}
}

// index answers with the links of the application. `path_for` needs no request,
// `url_for` needs the configured base URL, and both are looked up by route name,
// so a renamed route is a compile error at the call site.
fn index(mut c vix.Ctx) ! {
	state := c.app[State]()
	c.resp.json(Index{
		started: state.started
		users:   c.path_for(users.Route.index, {})!
		user:    c.url_for(users.Route.show, {
			'id': '1'
		})!
		posts:   c.path_for(posts.Route.index, {})!
	})
}

// build returns the whole application — state, controllers, pipeline and routes —
// so a test drives the routes the binary serves. `main` only adds the transport.
fn build() !&vix.App {
	app := vix.new(&State{
		started: time.now().str()
	})
	app.configure(
		env:      .dev
		base_url: 'http://127.0.0.1:8080'
	)
	users_ctrl := users.new()
	posts_ctrl := posts.new()
	app.routes(fn [users_ctrl, posts_ctrl] (mut r vix.Router) ! {
		r.pipeline('api', [vix.before(set_version)])!
		r.get('/', index)!
		r.group('/api/v1', fn [users_ctrl, posts_ctrl] (mut g vix.Group) ! {
			g.pipe('api')!
			g.get(users.Route.index, users_ctrl.index)!
			g.get(users.Route.show, users_ctrl.show)!
			g.get(posts.Route.index, posts_ctrl.index)!
			g.post(posts.Route.create, posts_ctrl.create)!
		})!
		// A member of a route enum without a route is a failed boot that names the
		// member, instead of a 404 in production.
		r.check_names[users.Route]()!
		r.check_names[posts.Route]()!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
