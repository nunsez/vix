module main

import time
import vix
import vix.adapter.fast
import vix.viper
import wire

// End-to-end benchmark: a real socket between the client and the server, so one row
// is the whole request path — the transport parser, the request mapping, the
// dispatch, the handler and the serializer. Both servers are measured on the same
// routes and the same client, one after the other, so the table is a comparison and
// not two runs on different days. The in-process numbers
// (`benchmarks/dispatch.v`) are the core cost; these rows are what a deployment
// pays.
//
//	v -prod run benchmarks/e2e.v
//
// The table is measured twice and the second pass is reported, because the first
// one pays for the CPU frequency ramp.
const e2e_iters = 5_000

// State is the application struct. The benchmark routes do not read it, but the
// application needs one, and it is what a real app holds.
@[heap]
struct State {}

// Payload is the JSON body of the `/json` route.
struct Payload {
	id   int
	name string
}

// RouteRow is one measured route.
struct RouteRow {
	label  string
	target string
}

const routes = [
	RouteRow{
		label:  'hello'
		target: '/'
	},
	RouteRow{
		label:  'json'
		target: '/json'
	},
	RouteRow{
		label:  '5 middleware'
		target: '/plugs'
	},
	RouteRow{
		label:  '1 param'
		target: '/users/42'
	},
]!

// Measurement is one reported row: the route, its cost and the checksum of what
// it returned, so a route that silently stopped producing a body would show up.
struct Measurement {
	label    string
	ns       i64
	checksum int
}

fn hello(mut c vix.Ctx) ! {
	c.resp.text('Hello, World!')
}

fn json_route(mut c vix.Ctx) ! {
	c.resp.json(Payload{
		id:   42
		name: 'vix'
	})
}

fn show_user(mut c vix.Ctx) ! {
	c.resp.text(c.req.param('id'))
}

fn middleware_handler(mut c vix.Ctx) ! {
	c.resp.text('middleware')
}

// stamp is one middleware layer of the `/plugs` route: it adds a response header
// through the context and calls the next handler. The header name is captured
// once, when the middleware is created.
fn stamp(name string) vix.Middleware {
	return fn [name] (next vix.Handler) vix.Handler {
		return fn [name, next] (mut c vix.Ctx) ! {
			c.resp.append_header_custom(name, '1')!
			next(mut c)!!
		}
	}
}

fn build() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
		r.get('/json', json_route)!
		r.get('/users/{id}', show_user)!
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
	return app
}

// measure runs the whole table once.
fn measure(mut conn wire.Conn) ![]Measurement {
	mut rows := []Measurement{cap: routes.len}
	for route in routes {
		mut checksum := 0
		start := time.sys_mono_now()
		for _ in 0 .. e2e_iters {
			reply := conn.do('GET', route.target)!
			if reply.status != 200 {
				return error('${route.label}: expected 200, got ${reply.status}')
			}
			checksum += reply.body_len
		}
		ns := i64((time.sys_mono_now() - start) / u64(e2e_iters))
		rows << Measurement{
			label:    route.label
			ns:       ns
			checksum: checksum
		}
	}
	return rows
}

fn main() {
	execute() or { panic(err) }
}

fn execute() ! {
	run_transport('fasthttp')!
	run_transport('viper')!
}

// run_transport measures one server end to end.
fn run_transport(name string) ! {
	mut app := build()!
	addr := wire.free_addr()!
	app.listen(addr)
	mut done := chan string{}
	spawn run_server(mut app, name, done)
	wire.wait_listening(addr, 5 * time.second)!
	mut conn := wire.dial(addr, 5 * time.second)!
	// The first pass is discarded: it pays for the CPU frequency ramp and for the
	// connection reaching its steady state.
	for _ in 0 .. 500 {
		conn.do('GET', '/')!
	}
	mut rows := []Measurement{}
	for _ in 0 .. 2 {
		rows = measure(mut conn)!
	}
	conn.close()!
	app.stop()!
	message := <-done
	if message != '' {
		return error('the server stopped with an error: ${message}')
	}
	println('end-to-end over loopback, ${name}, ${e2e_iters} requests per row, second pass')
	for row in rows {
		per_second := if row.ns > 0 { 1_000_000_000 / row.ns } else { 0 }
		println('${row.label:-12s} ${row.ns:7d} ns/op  ${per_second:7d} req/s  (checksum ${row.checksum})')
	}
}

fn run_server(mut app vix.App, name string, done chan string) {
	mut message := ''
	if name == 'viper' {
		// viper is the framework's own server: it takes the application directly
		// instead of a transport the application hands to `run`.
		viper.serve(mut app, viper.Options{}) or { message = err.msg() }
	} else {
		app.run(fast.new()) or { message = err.msg() }
	}
	done <- message
}
