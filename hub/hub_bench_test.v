module hub

import net
import os
import strconv

$if macos {
	#include <libproc.h>
}

// bench_idle_connections is how many long-lived connections the memory
// benchmark holds at once.
const bench_idle_connections = 10_000

fn C.proc_pidinfo(pid i32, flavor i32, arg i64, buffer voidptr, buffersize i32) i32

// C.proc_taskinfo is the macOS `struct proc_taskinfo`, which carries the
// resident set size of a process without forking a sampler. The benchmark cannot
// run `ps`: it holds ten thousand descriptors, and a spawn that inherits them
// fails.
struct C.proc_taskinfo {
	pti_virtual_size      u64
	pti_resident_size     u64
	pti_total_user        u64
	pti_total_system      u64
	pti_threads_user      u64
	pti_threads_system    u64
	pti_policy            i32
	pti_faults            i32
	pti_pageins           i32
	pti_cow_faults        i32
	pti_messages_sent     i32
	pti_messages_received i32
	pti_syscalls_mach     i32
	pti_syscalls_unix     i32
	pti_csw               i32
	pti_threadnum         i32
	pti_numrunning        i32
	pti_priority          i32
}

// BenchConn is the minimal hub.Conn the memory benchmark attaches. It carries
// only the descriptor, so the per-connection cost it adds is the wrapper itself
// and not a socket object.
struct BenchConn {
mut:
	fd int
}

fn (c &BenchConn) fd() int {
	return c.fd
}

fn (mut c BenchConn) close() ! {
	os.fd_close(c.fd)
}

// proc_pidtaskinfo is the `PROC_PIDTASKINFO` flavor of `proc_pidinfo`.
const proc_pidtaskinfo = 4

// test_idle_connection_memory records what one idle hub connection costs: the
// `Client`, its read buffer, and the map entries the loop keeps for it. The
// resident set is sampled after the sockets exist and before they are attached,
// so the number is the hub's own memory and not the test's sockets. It is gated
// behind VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod test hub/hub_bench_test.v
fn test_idle_connection_memory() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := listener.addr() or { panic(err) }
	mut peers := []int{cap: bench_idle_connections}
	mut servers := []int{cap: bench_idle_connections}
	for _ in 0 .. bench_idle_connections {
		peer := net.dial_tcp(addr.str()) or { panic(err) }
		server := listener.accept() or { panic(err) }
		peers << peer.handle
		servers << server.handle
	}
	pid := os.getpid()
	base := bench_rss_kb(pid)
	mut h := new(HubOpts{
		read_buffer: bench_read_buffer()
	}) or { panic(err) }
	for fd in servers {
		h.add_conn(&BenchConn{
			fd: fd
		}) or { panic(err) }
	}
	loaded := bench_rss_kb(pid)
	per := (loaded - base) * 1024 / i64(bench_idle_connections)
	println('idle connections: ${bench_idle_connections}')
	println('rss:              ${base} -> ${loaded} KB (+${loaded - base})')
	println('per connection:   ${per} B')
	assert h.conns.len == bench_idle_connections
	h.close()
	for fd in peers {
		os.fd_close(fd)
	}
	listener.close() or {}
}

// bench_read_buffer is the read buffer the benchmark asks for, so the buffer
// rows of the memory entry are one command with one environment variable. An
// empty or unparsable value asks for the default.
fn bench_read_buffer() int {
	value := os.getenv('VIX_BENCH_BUFFER')
	if value == '' {
		return 0
	}
	return int(strconv.parse_int(value, 10, 32) or { 0 })
}

// bench_rss_kb returns the current resident set size of `pid` in kilobytes, or
// -1 when the platform cannot report it.
fn bench_rss_kb(pid int) i64 {
	$if linux {
		statm := os.read_file('/proc/${pid}/statm') or { return -1 }
		fields := statm.fields()
		if fields.len < 2 {
			return -1
		}
		pages := strconv.parse_int(fields[1], 10, 64) or { return -1 }
		return pages * 4
	} $else $if macos {
		mut info := C.proc_taskinfo{}
		n := C.proc_pidinfo(i32(pid), proc_pidtaskinfo, 0, &info, i32(sizeof(C.proc_taskinfo)))
		if n <= 0 {
			return -1
		}
		return i64(info.pti_resident_size) / 1024
	} $else {
		return -1
	}
}
