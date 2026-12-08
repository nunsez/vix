module main

import time
import vix
import vix.adapter.fast
import wire

// End-to-end benchmark: a real socket between the client and the `fasthttp`
// adapter, so one row is the whole request path — the transport parser, the
// adapter mapping, the dispatch, the handler and the serializer. The in-process
// numbers (`benchmarks/dispatch.v`) are the core cost; these rows are what a
// deployment pays.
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
		label:  '5 plugs'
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

fn hello(mut _ vix.Ctx) !vix.Response {
	return vix.text('Hello, World!')
}

fn json_route(mut _ vix.Ctx) !vix.Response {
	return vix.json(Payload{
		id:   42
		name: 'vix'
	})
}

fn show_user(mut c vix.Ctx) !vix.Response {
	return vix.text(c.param('id'))
}

fn plugs_handler(mut _ vix.Ctx) !vix.Response {
	return vix.text('plugs')
}

// stamp is one middleware layer of the `/plugs` route: it adds a response header
// and calls the next handler. The header value is built once, when the plug is
// created, so the chain does not allocate per request.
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

fn build() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
		r.get('/json', json_route)!
		r.get('/users/{id}', show_user)!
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
	app := build()!
	addr := wire.free_addr()!
	app.listen(addr)
	mut done := chan string{}
	spawn run_server(app, done)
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
	println('end-to-end over loopback, ${e2e_iters} requests per row, second pass')
	for row in rows {
		per_second := if row.ns > 0 { 1_000_000_000 / row.ns } else { 0 }
		println('${row.label:-12s} ${row.ns:7d} ns/op  ${per_second:7d} req/s  (checksum ${row.checksum})')
	}
}

fn run_server(app &vix.App, done chan string) {
	mut message := ''
	app.run(fast.new()) or { message = err.msg() }
	done <- message
}
