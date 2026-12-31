module main

import net
import os
import strconv
import time
import vix
import vix.http1
import wire

// Burst-pool benchmark: one worker answers a burst of connections with 32 KiB
// `Bytes` responses while the clients do not read yet, then all responses are
// drained and the connections stay idle. The idle RSS delta over the baseline is
// what the lane pools and the one scratch retain after the burst; the peak delta
// is the memory held while the responses are pending. Run with `-gc none` to see
// explicit releases instead of collector retention.
//
//	v -prod run benchmarks/burst_pools.v -- --connections 100
//	v -prod -gc none run benchmarks/burst_pools.v -- --connections 100

const body_bytes = 32 * 1024

@[heap]
struct State {
	payload []u8
}

fn bytes_route(mut c vix.Ctx) ! {
	payload := c.app[State]().payload
	c.resp.bytes(fn [payload] (mut out []u8) ! {
		out << payload
	})!
}

fn rss_route(mut c vix.Ctx) ! {
	c.resp.text(rss_kb().str())
}

fn main() {
	if os.args.len >= 3 && os.args[1] == '--server' {
		workers := parse_flag_int(os.args, '--workers') or { 0 }
		run_server(os.args[2], workers) or { panic(err.msg()) }
		return
	}
	burst := has_flag(os.args, '--burst')
	connections := parse_flag_int(os.args, '--connections') or {
		if burst { 100 } else { 10_000 }
	}
	execute(connections, burst) or { panic(err.msg()) }
}

fn has_flag(args []string, name string) bool {
	for arg in args {
		if arg == name {
			return true
		}
	}
	return false
}

fn parse_flag_int(args []string, name string) ?int {
	mut i := 1
	for i + 1 < args.len {
		if args[i] == name {
			n := strconv.parse_int(args[i + 1], 10, 64) or { return none }
			if n <= 0 {
				return none
			}
			return int(n)
		}
		i++
	}
	return none
}

fn run_server(addr string, workers int) ! {
	app := vix.new(&State{
		payload: []u8{len: body_bytes}
	})
	if workers > 0 {
		app.configure(vix.Options{
			workers: workers
		})
	}
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', fn (mut c vix.Ctx) ! {
			c.resp.text('hello')
		})!
		r.get('/bytes', bytes_route)!
		r.get('/__rss', rss_route)!
	})!
	app.run(http1.new(listen: wire.listen(addr)))!
}

fn execute(connections int, burst bool) ! {
	addr := wire.free_addr()!
	mut server := os.new_process(os.executable())
	mut server_args := ['--server', addr]
	if burst {
		server_args << '--workers'
		server_args << '1'
	}
	server.set_args(server_args)
	server.run()
	defer {
		server.signal_kill()
		server.wait()
	}
	wire.wait_listening(addr, 10 * time.second)!
	baseline_rss := server_rss(addr)!

	if burst {
		mut conns := []&wire.Conn{cap: connections}
		for _ in 0 .. connections {
			mut conn := wire.dial(addr, 10 * time.second)!
			conn.send('GET', '/bytes')!
			conns << conn
		}
		time.sleep(200 * time.millisecond)
		peak_rss := server_rss(addr)!
		for mut conn in conns {
			reply := conn.read_reply()!
			if reply.status != 200 || reply.body_len != body_bytes {
				return error('unexpected reply: status ${reply.status}, body ${reply.body_len}')
			}
		}
		time.sleep(200 * time.millisecond)
		idle_rss := server_rss(addr)!
		for mut conn in conns {
			conn.close() or {}
		}
		conns.clear()
		time.sleep(1 * time.second)
		after_close_rss := server_rss(addr)!
		println('allocator ${allocator_name()}')
		println('burst connections ${connections}, body ${body_bytes} B, workers 1')
		println('rss baseline      ${baseline_rss} KB')
		println('rss peak pending  ${peak_rss} KB (${peak_rss - baseline_rss} KB)')
		println('rss idle retained ${idle_rss} KB (${idle_rss - baseline_rss} KB)')
		println('rss after close   ${after_close_rss} KB (allocator may retain pages)')
	} else {
		mut conns := []&wire.Conn{cap: connections}
		for _ in 0 .. connections {
			mut conn := wire.dial(addr, 10 * time.second)!
			reply := conn.do('GET', '/')!
			if reply.status != 200 || reply.body_len != 5 {
				return error('unexpected reply: status ${reply.status}, body ${reply.body_len}')
			}
			conns << conn
		}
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
	}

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

fn allocator_name() string {
	$if gcboehm ? {
		return 'boehm'
	} $else {
		return 'none'
	}
}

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
