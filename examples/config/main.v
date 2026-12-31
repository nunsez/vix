module main

import os
import vix
import vix.http1
import vix.socket_server
import vix.middleware.session

// State is the application state: what a handler reaches through `c.app[State]()`.
@[heap]
struct State {
	env vix.Env
}

// required returns an environment variable a deployment must set, and fails with a
// message that names it. A secret with a fallback in the code is a secret that leaks
// with the repository, so there is no default here.
fn required(name string) !string {
	value := os.getenv_opt(name) or { '' }
	if value == '' {
		return error('${name} is not set; export it before starting the server')
	}
	return value
}

// config is the one place the deployment settings are read. It returns the options
// `App.configure` takes: the environment fills what the code leaves unset, a value
// written here wins over the environment, and a required secret fails at startup
// instead of at the first request that needs it.
//
// There is no config file and no config type: `Options` is what the framework reads,
// and everything else is the application's own business. `main` calls this, and a test
// calls `build`, which calls it too — so a broken deployment fails the same way in
// both.
fn config() !vix.Options {
	// The environment fills the fields this call leaves unset: VIX_ENV,
	// VIX_BASE_URL, VIX_WORKERS and VIX_SHUTDOWN_TIMEOUT.
	opts := vix.Options{}.from_env()!
	env := opts.env or { vix.Env.dev }
	mut resolved := opts
	if resolved.base_url == '' {
		resolved.base_url = if env == .prod { '' } else { 'http://127.0.0.1:8080' }
	}
	// A secret is read here and not defaulted: the server does not start without
	// it, and the message names the variable.
	_ = required('SESSION_SECRET')!
	return resolved
}

// build returns the whole application — options, middleware and routes — so a test
// drives the routes the binary serves. `main` only adds the transport.
fn build() !&vix.App {
	return build_with(config()!)
}

fn build_with(opts vix.Options) !&vix.App {
	env := opts.env or { vix.Env.dev }
	app := vix.new(&State{
		env: env
	})
	app.configure(opts)
	store := session.CookieStore.new(secret: required('SESSION_SECRET')!)!
	// The run mode drives a security default: a session cookie is `Secure` in
	// production and not on a development server over plain HTTP.
	app.use(session.new(store, secure: env == .prod))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/health', health)!
		r.get('/', index)!
	})!
	return app
}

// health answers the probe a deployment points at, and names the run mode it booted
// in, which is what a misconfigured `VIX_ENV` shows up as.
fn health(mut c vix.Ctx) ! {
	state := c.app[State]()
	c.resp.json({
		'status': 'ok'
		'env':    state.env.str()
	})
}

// index is the landing page; /health reports the run mode.
fn index(mut c vix.Ctx) ! {
	c.resp.text('vix is running; see /health')
}

fn main() {
	opts := config()!
	app := build_with(opts)!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
