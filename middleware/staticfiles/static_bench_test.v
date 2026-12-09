module staticfiles

import compress.gzip
import os
import time
import vix
import vix.test

// Micro-benchmark for the static middleware's decision chain: the per-call cost of the
// two predicates that guard compression, the two operations the `gzip` path adds,
// and the cost of a whole request through the middleware. It is self-contained so that it
// runs both as a single file and as part of the directory, and it is gated behind
// VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test middleware/staticfiles/static_bench_test.v
const bench_call_iters = 300_000

// bench_req_iters is the request count of the end-to-end rows; a request costs
// microseconds, so it needs fewer iterations than a predicate.
const bench_req_iters = 30_000

// bench_mimes covers a hit on the first branch, a hit on a later one and a miss,
// which is where the order of the branches shows.
const bench_mimes = [
	'text/css; charset=utf-8',
	'application/javascript; charset=utf-8',
	'application/wasm',
	'image/png',
]

// bench_mount_paths is a request that is not under the mount and one that is, for
// the prefix test in `static_relative`.
const bench_mount_paths = ['/index.html', '/assets/style.css']

// bench_mount is the prefix both rows are matched against.
const bench_mount = '/assets'

// bench_encodings covers the value a browser sends, the short one and a refusal.
const bench_encodings = ['gzip, deflate, br, zstd', 'gzip', 'identity']

// BenchState is the application struct the bench hands to `vix.new`; the middleware
// needs an application to run in and nothing else.
struct BenchState {}

fn bench_asset(mut _ vix.Ctx) ! {}

// bench_root writes the file the request rows serve and returns its directory.
fn bench_root() string {
	dir := os.join_path(os.temp_dir(), 'vix_static_bench')
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'asset.css'), 'body { margin: 0 }\n'.repeat(40)) or {
		panic(err)
	}
	return dir
}

// bench_app builds an application whose only route is the catch-all the middleware
// falls through to.
fn bench_app(root string, compress bool) !&vix.App {
	mw := serve(root: root, gzip: compress)!
	app := vix.new(&BenchState{})
	app.routes(fn [mw] (mut r vix.Router) ! {
		r.use(mw)
		r.get('/{*path}', bench_asset)!
		r.head('/{*path}', bench_asset)!
	})!
	return app
}

// bench_compressible returns the checksum and the ns/op of `iters` calls. The
// argument has to depend on the loop counter: the predicate is pure, so with a
// constant argument the C compiler hoists the call out of the loop and the row
// measures zero. Four copies read through a runtime index defeat that, and the
// array read is part of what the row reports.
fn bench_compressible(mime string, iters int) (int, i64) {
	probe := [mime, mime, mime, mime]
	mut sink := 0
	sw := time.new_stopwatch()
	for i in 0 .. iters {
		if static_compressible(probe[i & 3]) {
			sink++
		}
	}
	return sink, sw.elapsed().nanoseconds() / iters
}

// bench_accepts is `bench_compressible` for the encoding predicate.
fn bench_accepts(encoding string, iters int) (int, i64) {
	probe := [encoding, encoding, encoding, encoding]
	mut sink := 0
	sw := time.new_stopwatch()
	for i in 0 .. iters {
		if static_accepts_gzip(probe[i & 3]) {
			sink++
		}
	}
	return sink, sw.elapsed().nanoseconds() / iters
}

// bench_relative is `bench_compressible` for the prefix test. A miss is the common
// case: the middleware runs for every request, and most of them are not under the mount.
fn bench_relative(raw string, iters int) (int, i64) {
	probe := [raw, raw, raw, raw]
	mut sink := 0
	sw := time.new_stopwatch()
	for i in 0 .. iters {
		rel := static_relative(probe[i & 3], bench_mount) or { '' }
		sink += rel.len
	}
	return sink, sw.elapsed().nanoseconds() / iters
}

// bench_read is the read the `gzip` path pays on every hit.
fn bench_read(path string, iters int) (int, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		read := os.read_bytes(path) or { panic(err) }
		sink += read.len
	}
	return sink, sw.elapsed().nanoseconds() / iters
}

// bench_pack is the deflate the `gzip` path pays on every hit.
fn bench_pack(bytes []u8, iters int) (int, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		packed := gzip.compress(bytes) or { panic(err) }
		sink += packed.len
	}
	return sink, sw.elapsed().nanoseconds() / iters
}

// bench_request returns the checksum and the ns/op of `iters` requests for `path`,
// sent with `accept` as the `Accept-Encoding` value.
fn bench_request(mut client test.Client, path string, accept string, iters int) (int, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		if accept != '' {
			client.header(.accept_encoding, accept)
		}
		sink += client.get(path).status()
	}
	return sink, sw.elapsed().nanoseconds() / iters
}

fn test_bench_static_conditions() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	// Every row is measured twice and the second pass is reported: the first pays
	// for the CPU frequency ramp, which is worth 2x on a row that costs
	// nanoseconds.
	mut sink := 0
	for mime in bench_mimes {
		first_sink, _ := bench_compressible(mime, bench_call_iters)
		sink += first_sink
		second_sink, ns := bench_compressible(mime, bench_call_iters)
		sink += second_sink
		println('static_compressible(${mime:-34}) ${ns:4} ns/op')
	}
	for raw in bench_mount_paths {
		first_sink, _ := bench_relative(raw, bench_call_iters)
		sink += first_sink
		second_sink, ns := bench_relative(raw, bench_call_iters)
		sink += second_sink
		println('static_relative(${raw:-20}) ${ns:4} ns/op')
	}
	for encoding in bench_encodings {
		first_sink, _ := bench_accepts(encoding, bench_call_iters)
		sink += first_sink
		second_sink, ns := bench_accepts(encoding, bench_call_iters)
		sink += second_sink
		println('static_accepts_gzip(${encoding:-20}) ${ns:4} ns/op')
	}
	asset := os.join_path(bench_root(), 'asset.css')
	bytes := os.read_bytes(asset) or { panic(err) }
	first_read, _ := bench_read(asset, bench_req_iters)
	sink += first_read
	read_sink, read_ns := bench_read(asset, bench_req_iters)
	sink += read_sink
	println('os.read_bytes(760 B)          ${read_ns:4} ns/op')
	first_pack, _ := bench_pack(bytes, bench_req_iters)
	sink += first_pack
	pack_sink, pack_ns := bench_pack(bytes, bench_req_iters)
	sink += pack_sink
	println('gzip.compress(760 B)          ${pack_ns:4} ns/op')
	for compress in [false, true] {
		app := bench_app(os.dir(asset), compress)!
		mut client := test.new(app)
		first_req, _ := bench_request(mut client, '/asset.css', 'gzip, deflate, br, zstd',
			bench_req_iters)
		sink += first_req
		req_sink, ns := bench_request(mut client, '/asset.css', 'gzip, deflate, br, zstd',
			bench_req_iters)
		sink += req_sink
		println('middleware request, gzip=${compress:-5}        ${ns:4} ns/op')
	}
	// Baseline: the same app and client without the middleware, so the rows above show
	// what the middleware itself costs.
	app := vix.new(&BenchState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/{*path}', bench_asset)!
		r.head('/{*path}', bench_asset)!
	})!
	mut bare := test.new(app)
	first_bare, _ := bench_request(mut bare, '/asset.css', '', bench_req_iters)
	sink += first_bare
	bare_sink, bare_ns := bench_request(mut bare, '/asset.css', '', bench_req_iters)
	sink += bare_sink
	println('request, no middleware              ${bare_ns:4} ns/op')
	println('sink ${sink}')
}
