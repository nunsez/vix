module assets

import compress.gzip
import compress.zstd
import os
import time
import vix
import vix.test

// Micro-benchmark for the static mount's decision chain: the per-call cost of the
// two predicates that guard compression, the two operations the `gzip` path adds,
// and the cost of a whole request through the mount. It is self-contained so that it
// runs both as a single file and as part of the directory, and it is gated behind
// VIX_BENCH so that `v test .` stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test plugin/assets/assets_bench_test.v
const bench_call_iters = 300_000

// bench_req_iters is the request count of the end-to-end rows; a request costs
// microseconds, so it needs fewer iterations than a predicate.
const bench_req_iters = 30_000

// bench_scan_files is the size of the tree the registration row indexes.
const bench_scan_files = 1000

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

// bench_encodings covers the value a browser sends, the short one, one that carries a
// quality — the only row that parses a number — and a refusal.
const bench_encodings = ['gzip, deflate, br, zstd', 'gzip', 'gzip;q=0.8', 'identity']

// BenchState is the application struct the bench hands to `vix.new`; the mount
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
	// The sidecar row serves this instead of the original, so it is a real file of the
	// same order of size and the adapter stats it the same way.
	os.write_file(os.join_path(dir, 'asset.css.zst'), 'z'.repeat(200)) or { panic(err) }
	return dir
}

// bench_app builds an application with a root static mount, which is the route the
// request rows measure.
fn bench_app(root string, encoders []Encoder, precompressed []Precompressed, scan bool) !&vix.App {
	app := vix.new(&BenchState{})
	app.routes(fn [root, encoders, precompressed, scan] (mut r vix.Router) ! {
		mount(mut r, '', StaticOpts{
			root:          root
			encoders:      encoders
			precompressed: precompressed
			scan:          scan
		})!
	})!
	return app
}

// BenchRow is one mount configuration the request rows compare. The rows share
// the application, the asset and the client, so they differ in nothing but the
// mount.
struct BenchRow {
	label   string
	codec   string
	sidecar bool
	scan    bool
}

const bench_rows = [
	BenchRow{'gzip=false', 'none', false, false},
	BenchRow{'gzip=true', 'gzip', false, false},
	BenchRow{'zstd=true', 'zstd', false, false},
	BenchRow{'sidecar=true', 'none', true, false},
	BenchRow{'scan=true', 'none', false, true},
	BenchRow{'scan+sidecar=true', 'none', true, true},
]

// bench_encoders is the coding list of one row: empty for the uncompressed rows, one
// entry for the compressed ones.
fn bench_encoders(codec string) []Encoder {
	return match codec {
		'gzip' { [Encoder{'gzip', gzip.compress}] }
		'zstd' {
			[Encoder{'zstd', fn (b []u8) ![]u8 {
				return zstd.compress(b)
			}}]
		}
		else { []Encoder{} }
	}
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

// bench_accepts is `bench_compressible` for the coding negotiation. It also reports the
// bytes the loop left on the heap, so a row that allocates per call cannot pass for one
// that does not.
fn bench_accepts(encoding string, iters int) (int, i64, i64) {
	probe := [encoding, encoding, encoding, encoding]
	mut sink := 0
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	for i in 0 .. iters {
		if static_quality(probe[i & 3], 'gzip') > 0 {
			sink++
		}
	}
	ns := sw.elapsed().nanoseconds() / iters
	after := gc_heap_usage().total_bytes
	return sink, ns, i64(after) - i64(before)
}

// bench_relative is `bench_compressible` for the prefix test. A miss is the common
// case: the mount runs for every request, and most of them are not under the mount.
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

// bench_pack is the encode a compressed path pays on every hit: `gzip` for the deflate
// rows and `zstd` for the coding a caller supplies.
fn bench_pack(codec string, bytes []u8, iters int) (int, i64) {
	mut sink := 0
	sw := time.new_stopwatch()
	for _ in 0 .. iters {
		packed := if codec == 'zstd' {
			zstd.compress(bytes) or { panic(err) }
		} else {
			gzip.compress(bytes) or { panic(err) }
		}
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

// bench_scan_tree writes `count` files into a fresh directory and returns it, so the
// registration row can be measured against a known tree.
fn bench_scan_tree(count int, sidecar bool) string {
	dir := os.join_path(os.temp_dir(), 'vix_static_bench_scan')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	for i in 0 .. count {
		os.write_file(os.join_path(dir, 'asset_${i}.css'), 'x') or { panic(err) }
		if sidecar {
			os.write_file(os.join_path(dir, 'asset_${i}.css.zst'), 'z') or { panic(err) }
		}
	}
	return dir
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
		first_sink, _, _ := bench_accepts(encoding, bench_call_iters)
		sink += first_sink
		second_sink, ns, heap := bench_accepts(encoding, bench_call_iters)
		sink += second_sink
		println('static_quality gzip(${encoding:-20}) ${ns:4} ns/op, ${heap / bench_call_iters:3} B/op')
	}
	asset := os.join_path(bench_root(), 'asset.css')
	bytes := os.read_bytes(asset) or { panic(err) }
	first_read, _ := bench_read(asset, bench_req_iters)
	sink += first_read
	read_sink, read_ns := bench_read(asset, bench_req_iters)
	sink += read_sink
	println('os.read_bytes(760 B)          ${read_ns:4} ns/op')
	for codec in ['gzip', 'zstd'] {
		first_pack, _ := bench_pack(codec, bytes, bench_req_iters)
		sink += first_pack
		pack_sink, pack_ns := bench_pack(codec, bytes, bench_req_iters)
		sink += pack_sink
		println('${codec}.compress(760 B)          ${pack_ns:4} ns/op')
	}
	for row in bench_rows {
		precompressed := if row.sidecar {
			[Precompressed{'zstd', '.zst'}]
		} else {
			[]Precompressed{}
		}
		app := bench_app(os.dir(asset), bench_encoders(row.codec), precompressed, row.scan)!
		mut client := test.new(app)
		// A row that fell through to the catch-all would measure the router instead of
		// the mount, and the status is the only thing that tells them apart.
		status := client.get('/asset.css').status()
		assert status == 200, '${row.label}: expected 200, got ${status}'
		first_req, _ := bench_request(mut client, '/asset.css', 'gzip, deflate, br, zstd',
			bench_req_iters)
		sink += first_req
		req_sink, ns := bench_request(mut client, '/asset.css', 'gzip, deflate, br, zstd',
			bench_req_iters)
		sink += req_sink
		println('mount request, ${row.label:-10}   ${ns:4} ns/op')
	}
	// Baseline: the same app and client without the mount, so the rows above show
	// what the mount itself costs.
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
	println('request, no mount              ${bare_ns:4} ns/op')
	// The index moves the cost of a lookup to registration, so the row that matters
	// for it is the build, not the request.
	for sidecar in [false, true] {
		tree := bench_scan_tree(bench_scan_files, sidecar)
		precompressed := if sidecar { [Precompressed{'zstd', '.zst'}] } else { []Precompressed{} }
		// The first build pays for the allocator and the directory cache, so it is
		// discarded and the second one is reported, as in the request rows.
		_ := handler('', StaticOpts{ root: tree, scan: true, precompressed: precompressed }, bench_asset)!
		before_scan := gc_memory_use()
		sw_scan := time.new_stopwatch()
		mw := handler('', StaticOpts{ root: tree, scan: true, precompressed: precompressed }, bench_asset)!
		scan_ns := sw_scan.elapsed().nanoseconds()
		scan_bytes := gc_memory_use() - before_scan
		_ := mw
		println('scan registration, ${bench_scan_files} files, sidecar=${sidecar:-5}  ${scan_ns / bench_scan_files} ns/file, ${scan_bytes / bench_scan_files} B/file')
	}
	println('sink ${sink}')
}
