module main

#include <time.h>

import net
import os
import strconv
import strings
import time
import vix
import vix.viper
import wire

// Real-socket benchmark of HTML rendering through the public API: a 25 KB and a
// 100 KB page, each rendered with `Response.html` (builder -> string) and
// `Response.html_bytes` (directly into the reusable response buffer), over a
// keep-alive pipelined connection to a `viper` server in a child process.
//
//	v -prod run benchmarks/html_render.v
//	v -prod -prealloc run benchmarks/html_render.v
//
// The server runs in a child process, so CPU, heap and RSS belong to the server
// alone and the benchmark's own client allocations cannot leak into the memory
// numbers. The client sends batches of `batch_depth` requests before reading the
// answers, which removes the loopback round trip from the measurement. The table
// is measured twice and the second pass is reported.

const target_25k = 25 * 1024
const target_100k = 100 * 1024
const iters_25k = 32_000
const iters_100k = 16_000
const warmup_25k = 3_200
const warmup_100k = 1_600
const batch_depth = 16

const page_header = '<!doctype html><html><head><meta charset="utf-8"><title>vix benchmark page</title></head><body><main>'
const page_footer = '</main></body></html>'

// PageSpec is the number of sections that reaches the target size and the exact
// rendered length, so every measured response can be verified.
struct PageSpec {
	sections     int
	expected_len int
}

// State is the application struct: the page specs and the `html_bytes` producers
// are built once, and the stats fields carry the server-side measurement.
@[heap]
struct State {
	spec25      PageSpec
	spec100     PageSpec
	producer25  vix.BytesProducer = unsafe { nil }
	producer100 vix.BytesProducer = unsafe { nil }
mut:
	cpu_before    i64
	rss_before_kb i64
	heap_before   u64
}

// Target is one measured route.
struct Target {
	label    string
	path     string
	expected int
	iters    int
	warmup   int
}

// Row is one reported measurement.
struct Row {
	label         string
	ns            i64
	cpu_ns        i64
	cpu_pct       f64
	alloc_b       f64
	heap_tracked  bool
	rss_before_kb i64
	rss_after_kb  i64
	checksum      int
}

// Stats is the server-side measurement returned by `/__stats/stop`.
struct Stats {
	cpu_ns        i64
	rss_before_kb i64
	rss_after_kb  i64
	heap_delta    u64
	heap_tracked  bool
}

// BenchConfig is the body-buffer policy passed to the server child process.
struct BenchConfig {
mut:
	body_buffer_max int
}

// parse_config reads `--body-buffer-max N` from `args`, starting at `start`;
// unknown arguments are ignored so the parent and the server child can share the
// parser.
fn parse_config(args []string, start int) BenchConfig {
	mut cfg := BenchConfig{}
	mut i := start
	for i < args.len {
		if args[i] == '--body-buffer-max' && i + 1 < args.len {
			cfg.body_buffer_max = int(strconv.parse_int(args[i + 1], 10, 64) or { 0 })
			i += 2
			continue
		}
		i++
	}
	return cfg
}

// section_len is the exact length of the section with index `i`.
fn section_len(i int) int {
	digits := i.str().len
	return '<section id="item-"><h2>Item </h2><p>Some text for item .</p></section>'.len + digits * 3
}

// page_spec returns the section count that reaches at least `target` bytes.
fn page_spec(target int) PageSpec {
	mut total := page_header.len + page_footer.len
	mut sections := 0
	for total < target {
		total += section_len(sections)
		sections++
	}
	return PageSpec{
		sections:     sections
		expected_len: total
	}
}

// render_html_builder renders a page into a string builder, the way a template
// that returns a string does.
fn render_html_builder(mut sb strings.Builder, spec PageSpec) {
	sb.write_string(page_header)
	for i in 0 .. spec.sections {
		sb.write_string('<section id="item-')
		sb.write_decimal(i64(i))
		sb.write_string('"><h2>Item ')
		sb.write_decimal(i64(i))
		sb.write_string('</h2><p>Some text for item ')
		sb.write_decimal(i64(i))
		sb.write_string('.</p></section>')
	}
	sb.write_string(page_footer)
}

// append_bytes appends `len` bytes from `ptr` to a byte buffer, copying directly
// when the reused buffer already has the capacity.
@[inline]
fn append_bytes(mut out []u8, ptr &u8, len int) {
	if len <= 0 || ptr == unsafe { nil } {
		return
	}
	if len <= out.cap - out.len {
		unsafe {
			vmemcpy(&u8(out.data) + out.len, ptr, len)
			out.len += len
		}
		return
	}
	unsafe { out.push_many(ptr, len) }
}

// append_str appends a string to a byte buffer without an intermediate copy.
@[inline]
fn append_str(mut out []u8, s string) {
	append_bytes(mut out, s.str, s.len)
}

// append_decimal appends a non-negative decimal integer to a byte buffer without
// allocating a string.
@[inline]
fn append_decimal(mut out []u8, n int) {
	if n == 0 {
		append_bytes(mut out, c'0', 1)
		return
	}
	mut buf := [20]u8{}
	mut v := n
	mut i := buf.len
	for v > 0 {
		i--
		buf[i] = u8(int(`0`) + v % 10)
		v /= 10
	}
	append_bytes(mut out, &buf[i], buf.len - i)
}

// render_html_bytes renders the same page directly into the response buffer.
fn render_html_bytes(mut out []u8, spec PageSpec) {
	// The producer knows the page size, so it reserves the buffer once instead
	// of growing from zero on every request under `-prealloc`.
	out.ensure_cap(spec.expected_len)
	append_str(mut out, page_header)
	for i in 0 .. spec.sections {
		append_str(mut out, '<section id="item-')
		append_decimal(mut out, i)
		append_str(mut out, '"><h2>Item ')
		append_decimal(mut out, i)
		append_str(mut out, '</h2><p>Some text for item ')
		append_decimal(mut out, i)
		append_str(mut out, '.</p></section>')
	}
	append_str(mut out, page_footer)
}

fn html_25(mut c vix.Ctx) ! {
	spec := c.app[State]().spec25
	mut sb := strings.new_builder(spec.expected_len)
	render_html_builder(mut sb, spec)
	c.resp.html(sb.str())
}

fn html_100(mut c vix.Ctx) ! {
	spec := c.app[State]().spec100
	mut sb := strings.new_builder(spec.expected_len)
	render_html_builder(mut sb, spec)
	c.resp.html(sb.str())
}

fn bytes_25(mut c vix.Ctx) ! {
	c.resp.html_bytes(c.app[State]().producer25)!
}

fn bytes_100(mut c vix.Ctx) ! {
	c.resp.html_bytes(c.app[State]().producer100)!
}

fn stats_start(mut c vix.Ctx) ! {
	c.app[State]().start_stats()
	c.resp.text('ok')
}

fn stats_stop(mut c vix.Ctx) ! {
	c.resp.text(c.app[State]().stop_stats())
}

fn stats_info(mut c vix.Ctx) ! {
	c.resp.text(allocator_name())
}

fn (mut s State) start_stats() {
	s.cpu_before = cpu_ns()
	s.rss_before_kb = rss_kb()
	s.heap_before = gc_heap_usage().total_bytes
}

fn (mut s State) stop_stats() string {
	cpu_delta := cpu_ns() - s.cpu_before
	rss_after := rss_kb()
	heap_after := gc_heap_usage().total_bytes
	heap_delta := if heap_after >= s.heap_before {
		heap_after - s.heap_before
	} else {
		u64(0)
	}
	tracked := if heap_after > 0 { '1' } else { '0' }
	return '${cpu_delta} ${s.rss_before_kb} ${rss_after} ${heap_delta} ${tracked}'
}

fn build(spec25 PageSpec, spec100 PageSpec, cfg BenchConfig) !&vix.App {
	state := &State{
		spec25:      spec25
		spec100:     spec100
		producer25:  fn [spec25] (mut out []u8) ! {
			render_html_bytes(mut out, spec25)
		}
		producer100: fn [spec100] (mut out []u8) ! {
			render_html_bytes(mut out, spec100)
		}
	}
	app := vix.new(state)
	app.configure(workers: 1, body_buffer_max: cfg.body_buffer_max)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/html/25', html_25)!
		r.get('/html/100', html_100)!
		r.get('/bytes/25', bytes_25)!
		r.get('/bytes/100', bytes_100)!
		r.get('/__stats/start', stats_start)!
		r.get('/__stats/stop', stats_stop)!
		r.get('/__stats/info', stats_info)!
	})!
	return app
}

// cpu_ns returns the process CPU time in nanoseconds. `clock()` counts ticks of
// CLOCKS_PER_SEC, which is 1 000 000 on POSIX and 1 000 on Windows.
fn cpu_ns() i64 {
	$if windows {
		return i64(C.clock()) * 1_000_000
	} $else {
		return i64(C.clock()) * 1_000
	}
}

// rss_kb returns the resident set size of this process in kilobytes, or -1 when
// the platform cannot report it.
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

// allocator_name reports which allocator this binary was built with.
fn allocator_name() string {
	$if prealloc {
		return '-prealloc'
	} $else {
		return 'gc'
	}
}

// http_get_body makes a one-shot `Connection: close` request and returns the body.
fn http_get_body(addr string, path string) !string {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write_string('GET ${path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')!
	mut buf := []u8{len: 4096}
	mut acc := []u8{}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		acc << buf[..n]
	}
	conn.close()!
	text := acc.bytestr()
	head_end := text.index('\r\n\r\n') or { return error('no head in the answer to ${path}') }
	return text[head_end + 4..]
}

fn parse_stats(text string) !Stats {
	parts := text.trim_space().split(' ')
	if parts.len != 5 {
		return error('bad stats answer: "${text}"')
	}
	cpu := strconv.parse_int(parts[0], 10, 64)!
	rss_before := strconv.parse_int(parts[1], 10, 64)!
	rss_after := strconv.parse_int(parts[2], 10, 64)!
	heap := strconv.parse_int(parts[3], 10, 64)!
	return Stats{
		cpu_ns:        cpu
		rss_before_kb: rss_before
		rss_after_kb:  rss_after
		heap_delta:    u64(heap)
		heap_tracked:  parts[4] == '1'
	}
}

// measure_one warms one route on a pipelined connection and then times it between
// the server's `/__stats/start` and `/__stats/stop` markers.
fn measure_one(addr string, target Target) !Row {
	mut conn := wire.dial(addr, 5 * time.second)!
	mut warmed := 0
	for warmed + batch_depth <= target.warmup {
		body := conn.do_batch('GET', target.path, batch_depth)!
		if body != target.expected * batch_depth {
			conn.close()!
			return error('${target.label}: warmup expected ${target.expected * batch_depth} body bytes, got ${body}')
		}
		warmed += batch_depth
	}
	_ := http_get_body(addr, '/__stats/start')!
	sw := time.new_stopwatch()
	mut checksum := 0
	mut sent := 0
	for sent + batch_depth <= target.iters {
		body := conn.do_batch('GET', target.path, batch_depth)!
		if body != target.expected * batch_depth {
			conn.close()!
			return error('${target.label}: expected ${target.expected * batch_depth} body bytes, got ${body}')
		}
		checksum += body
		sent += batch_depth
	}
	wall_ns := sw.elapsed().nanoseconds()
	stats := parse_stats(http_get_body(addr, '/__stats/stop')!)!
	conn.close()!
	requests := f64(sent)
	return Row{
		label:         target.label
		ns:            i64(f64(wall_ns) / requests)
		cpu_ns:        i64(f64(stats.cpu_ns) / requests)
		cpu_pct:       if wall_ns > 0 { f64(stats.cpu_ns) / f64(wall_ns) * 100.0 } else { 0 }
		alloc_b:       if stats.heap_tracked { f64(stats.heap_delta) / requests } else { 0 }
		heap_tracked:  stats.heap_tracked
		rss_before_kb: stats.rss_before_kb
		rss_after_kb:  stats.rss_after_kb
		checksum:      checksum
	}
}

fn measure_table(addr string, targets []Target) ![]Row {
	mut rows := []Row{cap: targets.len}
	for target in targets {
		rows << measure_one(addr, target)!
	}
	return rows
}

fn print_table(rows []Row, pass int, allocator string, cfg BenchConfig) {
	mut policy := ''
	if cfg.body_buffer_max > 0 {
		policy += ' body_buffer_max ${cfg.body_buffer_max}'
	}
	println('html render, viper over loopback (pipelined ${batch_depth}), allocator ${allocator}${policy}, pass ${pass}')
	for row in rows {
		rps := if row.ns > 0 { 1_000_000_000 / row.ns } else { 0 }
		alloc := if row.heap_tracked {
			'${row.alloc_b:7.0f} B/req'
		} else {
			'      n/a'
		}
		rss_delta := if row.rss_before_kb >= 0 && row.rss_after_kb >= 0 {
			row.rss_after_kb - row.rss_before_kb
		} else {
			-1
		}
		println('${row.label:-12s} ${row.ns:7d} ns/req ${rps:7d} req/s  cpu ${row.cpu_ns:7d} ns/req ${row.cpu_pct:5.0f}%  alloc ${alloc}  rss ${f64(row.rss_after_kb) / 1024.0:6.1f} MB (${rss_delta:6d} KB, checksum ${row.checksum})')
	}
}

fn main() {
	if os.args.len >= 3 && os.args[1] == '--server' {
		cfg := parse_config(os.args, 3)
		run_server(os.args[2], cfg) or { panic(err.msg()) }
		return
	}
	cfg := parse_config(os.args, 1)
	execute(cfg) or { panic(err.msg()) }
}

fn execute(cfg BenchConfig) ! {
	spec25 := page_spec(target_25k)
	spec100 := page_spec(target_100k)
	targets := [
		Target{
			label:    'html 25k'
			path:     '/html/25'
			expected: spec25.expected_len
			iters:    iters_25k
			warmup:   warmup_25k
		},
		Target{
			label:    'html 100k'
			path:     '/html/100'
			expected: spec100.expected_len
			iters:    iters_100k
			warmup:   warmup_100k
		},
		Target{
			label:    'bytes 25k'
			path:     '/bytes/25'
			expected: spec25.expected_len
			iters:    iters_25k
			warmup:   warmup_25k
		},
		Target{
			label:    'bytes 100k'
			path:     '/bytes/100'
			expected: spec100.expected_len
			iters:    iters_100k
			warmup:   warmup_100k
		},
	]
	addr := wire.free_addr()!
	mut server := os.new_process(os.executable())
	mut server_args := ['--server', addr]
	if cfg.body_buffer_max > 0 {
		server_args << '--body-buffer-max'
		server_args << cfg.body_buffer_max.str()
	}
	server.set_args(server_args)
	server.run()
	wire.wait_listening(addr, 10 * time.second) or {
		server.signal_kill()
		server.wait()
		return err
	}
	server_allocator := http_get_body(addr, '/__stats/info')!.trim_space()
	for pass in 1 .. 3 {
		rows := measure_table(addr, targets)!
		if pass == 2 {
			print_table(rows, pass, server_allocator, cfg)
		}
	}
	server.signal_term()
	server.wait()
}

fn run_server(addr string, cfg BenchConfig) ! {
	spec25 := page_spec(target_25k)
	spec100 := page_spec(target_100k)
	mut app := build(spec25, spec100, cfg)!
	app.listen(addr)
	app.run(viper.new())!
}
