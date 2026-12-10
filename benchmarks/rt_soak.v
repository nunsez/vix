module main

import net
import os
import strconv
import time
import vix
import vix.rt

// A soak of the spawn runtime: it opens `--connections` TCP pairs, hands the
// server side of each to `rt.serve` with a handler that blocks in a read, and
// records the resident set and the thread count with every connection running.
// `App.stop` then closes every connection, the handlers return, and the same two
// numbers are recorded again, so the per-connection cost of one OS thread is
// visible instead of guessed.
//
//	v -prod run benchmarks/rt_soak.v
//	v -prod run benchmarks/rt_soak.v -- --connections 1000
//
// The handler allocates nothing per connection beyond the runtime's own
// bookkeeping, so the difference between the two samples is the thread and the
// read buffer of one detached connection.
const default_connections = 200

// State is the application struct: the runtime needs an application, and this
// benchmark has no state of its own.
@[heap]
struct State {}

// Args is the command line of the benchmark.
struct Args {
mut:
	connections int = default_connections
}

fn main() {
	mut args := Args{}
	for i, arg in os.args {
		if arg == '--connections' && i + 1 < os.args.len {
			args.connections = strconv.parse_int(os.args[i + 1], 10, 32) or {
				eprintln('rt_soak: --connections expects a number, got "${os.args[i + 1]}"')
				exit(2)
			}
		}
	}
	run(args.connections)!
}

fn run(connections int) ! {
	app := vix.new(&State{})
	app.configure(shutdown_timeout: 10 * time.second)
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	pid := os.getpid()
	base_rss := rss_kb(pid)
	base_threads := thread_count(pid)
	mut peers := []&net.TcpConn{cap: connections}
	for _ in 0 .. connections {
		mut peer := net.dial_tcp(addr.str())!
		mut conn := listener.accept()!
		peers << peer
		rt.serve(app, conn, block_in_read)!
	}
	loaded_rss := rss_kb(pid)
	loaded_threads := thread_count(pid)
	// The runtime registers a connection before it starts the thread, so a sample
	// taken right after `serve` returns is the steady state, not a partial one.
	start := time.sys_mono_now()
	app.stop()!
	stop_ms := (time.sys_mono_now() - start) / u64(time.millisecond)
	for mut peer in peers {
		peer.close() or {}
	}
	listener.close()!
	idle_rss := rss_kb(pid)
	idle_threads := thread_count(pid)
	println('connections: ${connections}')
	println('rss:         ${base_rss} -> ${loaded_rss} KB (+${loaded_rss - base_rss}) -> ${idle_rss} KB after stop')
	println('threads:     ${base_threads} -> ${loaded_threads} (+${loaded_threads - base_threads}) -> ${idle_threads} after stop')
	println('stop:        ${stop_ms} ms')
	println('per conn:    ${(loaded_rss - base_rss) / i64(connections)} KB, ${(loaded_threads - base_threads) / connections} thread(s)')
}

// block_in_read is the detached handler of the soak: it waits on the socket until
// the shutdown closes it, which is what a long-lived connection does between
// messages.
fn block_in_read(mut conn vix.Conn) ! {
	mut buf := []u8{len: 512}
	for {
		n := conn.read(mut buf) or { return }
		if n == 0 {
			return
		}
	}
}

// rss_kb returns the resident set size of `pid` in kilobytes, or -1 when the
// platform cannot report it.
fn rss_kb(pid int) i64 {
	$if windows {
		return -1
	} $else {
		res := os.exec(['ps', '-o', 'rss=', '-p', pid.str()])
		if res.exit_code != 0 {
			return -1
		}
		return strconv.parse_int(res.output.trim_space(), 10, 64) or { -1 }
	}
}

// thread_count returns how many threads `pid` has, or -1 when the platform cannot
// report it: `/proc` on Linux and `ps -M` on macOS and the BSDs.
fn thread_count(pid int) int {
	$if linux {
		entries := os.ls('/proc/${pid}/task') or { return -1 }
		return entries.len
	} $else {
		res := os.exec(['ps', '-M', pid.str()])
		if res.exit_code != 0 {
			return -1
		}
		lines := res.output.trim_space().split_into_lines()
		if lines.len <= 1 {
			return -1
		}
		return lines.len - 1
	}
}
