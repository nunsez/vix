module main

import os
import vix
import vix.adapter.fast

// vix side of the cross-framework comparison. Two routes: `/` with no plug and
// `/plugs` with five plugs that each add one response header, so the difference
// between the rows is the plug chain and nothing else.
//
//	ADDR=127.0.0.1:18081 v -prod run benchmarks/compare/vix_app.v
//	ADDR=127.0.0.1:18081 v -prod -gc none -prealloc run benchmarks/compare/vix_app.v

// State is the application struct every vix app needs.
@[heap]
struct State {}

fn hello(mut _ vix.Ctx) !vix.Response {
	return vix.text('Hello, World!')
}

fn plugs_handler(mut _ vix.Ctx) !vix.Response {
	return vix.text('plugs')
}

// stamp is one middleware layer: it adds a header to the response and returns it.
// The header is built once, when the plug is created.
fn stamp(name string) vix.Plug {
	header := vix.HeaderKV{
		key:   name
		value: '1'
	}
	return fn [header] (next vix.Handler) vix.Handler {
		return fn [header, next] (mut c vix.Ctx) !vix.Response {
			mut resp := next(mut c)!
			resp.headers << header
			return resp
		}
	}
}

fn main() {
	addr := os.getenv_opt('ADDR') or { '127.0.0.1:18081' }
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
		r.get('/plugs', plugs_handler,
			plugs: [
				stamp('X-Plug-1'),
				stamp('X-Plug-2'),
				stamp('X-Plug-3'),
				stamp('X-Plug-4'),
				stamp('X-Plug-5'),
			]
		)!
	})!
	app.listen(addr)
	app.run(fast.new()) or { panic(err.msg()) }
}
