module main

// The `json` profile's document work, measured without a socket: `app --bench-json
// <corpus-dir>` reads the arena's request corpus, runs every body through the same
// parse and encode the route uses, and prints the throughput of each phase.
//
// It exists because the profile's number on the board is a mix of this and the
// transport, and a change to the parser needs a number of its own. Best of
// several rounds, so a scheduling hiccup does not decide the result.
import os
import strings
import time
import vix.jsondoc

// bench_rounds is how many times each phase runs; the fastest round is reported.
const bench_rounds = 15

fn run_json_bench(dir string) ! {
	bodies, total := bench_corpus(dir)!
	if bodies.len == 0 {
		return error('no .raw files with a JSON body in ${dir}')
	}
	println('${bodies.len} bodies, ${total / bodies.len} bytes average')
	for _ in 0 .. 3 {
		bench_parse(bodies)
		bench_full(bodies)
	}
	parse := best_of(bodies, bench_parse)
	full := best_of(bodies, bench_full)
	println('parse                ${bench_mbps(total, parse):7.1f} MB/s')
	println('parse+encode         ${bench_mbps(total, full):7.1f} MB/s')
}

// bench_corpus reads the bodies out of a directory of `.raw` requests, filling the
// `{RAND:lo:hi}` placeholders the load generator fills, so the corpus parses the
// way a real request does.
fn bench_corpus(dir string) !([][]u8, int) {
	mut bodies := [][]u8{}
	mut total := 0
	for n in 0 .. 4096 {
		data := os.read_file(os.join_path(dir, '${n:04d}.raw')) or { break }
		start := bench_body_start(data)
		if start < 0 {
			continue
		}
		body := bench_fill(data[start..].bytes())
		bodies << body
		total += body.len
	}
	return bodies, total
}

fn bench_body_start(data string) int {
	for k in 0 .. data.len - 3 {
		if data[k] == `\r` && data[k + 1] == `\n` && data[k + 2] == `\r` && data[k + 3] == `\n` {
			return k + 4
		}
	}
	return -1
}

fn bench_fill(src []u8) []u8 {
	mut sb := strings.new_builder(src.len)
	mut i := 0
	for i < src.len {
		if i + 6 < src.len && src[i] == `{` && src[i + 1..i + 6].bytestr() == 'RAND:' {
			mut end := i + 6
			for end < src.len && src[end] != `}` {
				end++
			}
			parts := src[i + 6..end].bytestr().split(':')
			if parts.len == 2 {
				lo := parts[0].i64()
				hi := parts[1].i64()
				sb.write_string(((lo + hi) / 2).str())
				i = end + 1
				continue
			}
		}
		sb.write_u8(src[i])
		i++
	}
	return sb
}

fn bench_mbps(total int, ns i64) f64 {
	if ns <= 0 {
		return 0
	}
	return f64(total) / (1024 * 1024) / (f64(ns) / 1e9)
}

fn best_of(bodies [][]u8, f fn ([][]u8) i64) i64 {
	mut best := i64(1) << 62
	for _ in 0 .. bench_rounds {
		ns := f(bodies)
		if ns < best {
			best = ns
		}
	}
	return best
}

fn bench_parse(bodies [][]u8) i64 {
	start := time.sys_mono_now()
	mut sink := 0
	for body in bodies {
		doc := jsondoc.parse(body) or { continue }
		sink += doc.root().len()
	}
	return bench_elapsed(start, sink)
}

fn bench_full(bodies [][]u8) i64 {
	start := time.sys_mono_now()
	mut sink := 0
	for body in bodies {
		mut doc := jsondoc.parse(body) or { continue }
		mut root := doc.root()
		reorder(mut root, 7)
		sink += doc.encode().len
	}
	return bench_elapsed(start, sink)
}

// bench_elapsed keeps the loop from being optimised away and guards against a
// zero clock reading, which would read as an infinite rate.
fn bench_elapsed(start i64, sink int) i64 {
	if sink == 0 {
		return 1
	}
	return time.sys_mono_now() - start
}
