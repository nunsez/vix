module main

import os
import strconv
import veb

// veb side of the cross-framework comparison. The routes and the middleware load
// mirror `vix_app.v`: `/` with no middleware, `/plugs` with five route
// middleware layers that each add one response header.
//
//	ADDR=127.0.0.1:18082 v -prod run benchmarks/compare/veb_app.v
//	ADDR=127.0.0.1:18082 v -prod -gc none -prealloc run benchmarks/compare/veb_app.v

pub struct Context {
	veb.Context
}

pub struct App {
	veb.Middleware[Context]
}

// index answers `/` with the fixed body the other servers send.
pub fn (app &App) index(mut ctx Context) veb.Result {
	return ctx.text('Hello, World!')
}

// middleware answers `/plugs` with the fixed body the other servers send.
pub fn (app &App) middleware(mut ctx Context) veb.Result {
	return ctx.text('middleware')
}

// stamp returns one middleware that adds a response header before the handler
// runs. The value is a literal, so the middleware does not allocate.
fn stamp(name string) veb.MiddlewareHandler[Context] {
	return fn [name] (mut ctx Context) bool {
		ctx.set_custom_header(name, '1') or {}
		return true
	}
}

fn main() {
	addr := os.getenv_opt('ADDR') or { '127.0.0.1:18082' }
	host, port := split_addr(addr)!
	mut app := &App{}
	app.route_use('/plugs', handler: stamp('X-Plug-1'))
	app.route_use('/plugs', handler: stamp('X-Plug-2'))
	app.route_use('/plugs', handler: stamp('X-Plug-3'))
	app.route_use('/plugs', handler: stamp('X-Plug-4'))
	app.route_use('/plugs', handler: stamp('X-Plug-5'))
	veb.run_at[App, Context](mut app, host: host, port: port, family: .ip)!
}

// split_addr turns `host:port` into its parts.
fn split_addr(addr string) !(string, int) {
	colon := addr.last_index(':') or { return error('ADDR must be host:port, got `${addr}`') }
	port := strconv.parse_int(addr[colon + 1..], 10, 32)!
	return addr[..colon], port
}
