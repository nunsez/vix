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

fn hello(mut c vix.Ctx) ! {
	c.resp.text('Hello, World!')
}

fn plugs_handler(mut c vix.Ctx) ! {
	c.resp.text('plugs')
}

// stamp is one middleware layer: it adds a header through the context and passes
// the request on.
fn stamp(name string) vix.Plug {
	return fn [name] (next vix.Handler) vix.Handler {
		return fn [name, next] (mut c vix.Ctx) ! {
			c.resp.append_header_custom(name, '1')!
			next(mut c)!!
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
