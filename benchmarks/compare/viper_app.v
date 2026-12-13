module main

import os
import vix
import vix.viper

// viper side of the cross-framework comparison: the same two routes as `vix_app.v`,
// served by the framework's own transport instead of the `fasthttp` adapter. The
// handler, the routes and the middleware are identical, so the difference between a
// `vix_*` row and a `viper_*` row is the transport and nothing else.
//
//	ADDR=127.0.0.1:18081 v -prod run benchmarks/compare/viper_app.v
//	ADDR=127.0.0.1:18081 v -prod -gc none -prealloc run benchmarks/compare/viper_app.v

// State is the application struct every vix app needs.
@[heap]
struct State {}

fn hello(mut c vix.Ctx) ! {
	c.resp.text('Hello, World!')
}

fn middleware_handler(mut c vix.Ctx) ! {
	c.resp.text('middleware')
}

// stamp is one middleware layer: it adds a header through the context and passes
// the request on.
fn stamp(name string) vix.Middleware {
	return fn [name] (next vix.Handler) vix.Handler {
		return fn [name, next] (mut c vix.Ctx) ! {
			c.resp.append_header_custom(name, '1')!
			next(mut c)!!
		}
	}
}

fn main() {
	addr := os.getenv_opt('ADDR') or { '127.0.0.1:18081' }
	mut app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
		r.get('/plugs', middleware_handler,
			middleware: [
				stamp('X-Plug-1'),
				stamp('X-Plug-2'),
				stamp('X-Plug-3'),
				stamp('X-Plug-4'),
				stamp('X-Plug-5'),
			]
		)!
	})!
	app.listen(addr)
	viper.serve(mut app, viper.Options{}) or { panic(err.msg()) }
}
