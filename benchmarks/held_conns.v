module main

import net
import os
import strconv
import time
import vix
import vix.http1
import wire

// Held-connection memory benchmark: opens a number of keep-alive connections to
// a `http1` server in a child process, sends one request on each, leaves them
// idle, and reports the server RSS delta per held connection. The RSS after the
// client closes them is informational only: a GC or allocator may retain freed
// pages, so it does not prove a leak; run the same command with `-gc none` to see
// the explicit release path and compare the allocator names.
//
//	v -prod run benchmarks/held_conns.v -- --connections 10000
//	v -prod -gc none run benchmarks/held_conns.v -- --connections 10000

@[heap]
struct State {}

fn hello(mut c vix.Ctx) ! {
	c.resp.text('hello')
}

fn rss(mut c vix.Ctx) ! {
	c.resp.text(rss_kb().str())
}

fn main() {
	if os.args.len >= 3 && os.args[1] == '--server' {
		run_server(os.args[2]) or { panic(err.msg()) }
		return
	}
	connections := parse_connections(os.args) or { 10_000 }
	execute(connections) or { panic(err.msg()) }
}

fn parse_connections(args []string) !int {
	mut i := 1
	for i < args.len {
		if args[i] == '--connections' && i + 1 < args.len {
			n := strconv.parse_int(args[i + 1], 10, 64)!
			if n <= 0 {
				return error('--connections must be positive')
			}
			return int(n)
		}
		i++
	}
	return 10_000
}

fn run_server(addr string) ! {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', hello)!
		r.get('/__rss', rss)!
	})!
	app.run(http1.new(listen: wire.listen(addr)))!
}

fn execute(connections int) ! {
	addr := wire.free_addr()!
	mut server := os.new_process(os.executable())
	server.set_args(['--server', addr])
	server.run()
	defer {
		server.signal_kill()
		server.wait()
	}
	wire.wait_listening(addr, 10 * time.second)!

	// Warm one connection and close it, so the baseline includes the server's
	// lazily allocated worker state.
	baseline_rss := server_rss(addr)!

	mut conns := []&wire.Conn{cap: connections}
	for _ in 0 .. connections {
		mut conn := wire.dial(addr, 10 * time.second)!
		reply := conn.do('GET', '/')!
		if reply.status != 200 || reply.body_len != 5 {
			return error('unexpected reply: status ${reply.status}, body ${reply.body_len}')
		}
		conns << conn
	}
	// Let the loop process the final reads and release the idle leases.
	time.sleep(200 * time.millisecond)
	held_rss := server_rss(addr)!
	delta_kb := held_rss - baseline_rss
	per_conn := if connections > 0 {
		f64(delta_kb) * 1024.0 / f64(connections)
	} else {
		0.0
	}

	for mut conn in conns {
		conn.close() or {}
	}
	conns.clear()
	time.sleep(1 * time.second)
	after_close_rss := server_rss(addr)!

	println('allocator ${allocator_name()}')
	println('connections ${connections}')
	println('rss baseline    ${baseline_rss} KB')
	println('rss held        ${held_rss} KB (${delta_kb} KB, ${per_conn:.0f} B/conn)')
	println('rss after close ${after_close_rss} KB (allocator may retain pages)')

	server.signal_term()
	server.wait()
}

fn server_rss(addr string) !i64 {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(10 * time.second)
	conn.write_string('GET /__rss HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')!
	mut raw := []u8{}
	mut buf := []u8{len: 256}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		raw << buf[..n]
	}
	conn.close() or {}
	text := raw.bytestr()
	body := text.all_after('\r\n\r\n').trim_space()
	return strconv.parse_int(body, 10, 64)
}

// allocator_name reports which allocator this binary was built with.
fn allocator_name() string {
	$if gcboehm ? {
		return 'boehm'
	} $else {
		return 'none'
	}
}

// rss_kb returns this process's resident set size in kilobytes, or -1 when the
// platform cannot report it.
fn rss_kb() i64 {
	$if windows {
		return -1
	} $else $if linux {
		status := os.read_file('/proc/self/status') or { return -1 }
		for line in status.split('\n') {
			if line.starts_with('VmRSS:') {
				value := line.all_after(':').trim_space().all_before(' ')
				return strconv.parse_int(value, 10, 64) or { -1 }
			}
		}
		return -1
	} $else {
		res := os.exec(['ps', '-o', 'rss=', '-p', os.getpid().str()])
		if res.exit_code != 0 {
			return -1
		}
		return strconv.parse_int(res.output.trim_space(), 10, 64) or { -1 }
	}
}
