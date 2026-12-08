module main

import os
import strconv
import fasthttp

// vfast_bare is the transport floor of the comparison: a V `fasthttp` server
// with no router, no middleware and no `vix`, answering every path with the same
// 13-byte body. It is not a framework row; it shows what the transport costs, so
// the difference between it and `vix_*` is the framework.
//
//	ADDR=127.0.0.1:18107 v -prod run benchmarks/compare/vfast_bare.v

// bare_handler appends one fixed response into the connection's write buffer.
fn bare_handler(_req fasthttp.HttpRequest, mut out []u8, _worker voidptr, mut _ctl fasthttp.ResponseControl) fasthttp.Step {
	out << 'HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 13\r\n\r\nHello, World!'.bytes()
	return .done
}

fn main() {
	execute() or { panic(err.msg()) }
}

fn execute() ! {
	addr := os.getenv_opt('ADDR') or { '127.0.0.1:18107' }
	colon := addr.last_index(':') or { return error('ADDR must be host:port, got `${addr}`') }
	port := strconv.parse_int(addr[colon + 1..], 10, 32)!
	mut server := fasthttp.new_server(fasthttp.ServerConfig{
		host:           addr[..colon]
		port:           port
		append_handler: bare_handler
	})!
	server.run()!
}
