module validate

import json2
import os
import time
import vix
import vix.test

const bench_body = '{"name":"ada","email":"ada@example.com","age":36,"address":{"city":"London"}}'

struct BenchAddress {
	city string @[Required; MinLen(2)]
}

struct BenchSignup {
	name    string @[Required; MinLen(2); MaxLen(64)]
	email   string @[Required; Email]
	age     int    @[Min(13); Max(120)]
	address BenchAddress
}

@[heap]
struct BenchState {}

struct BenchRow {
	ns    i64
	bytes u64
	ok    int
}

// test_validate_bench measures the validation pieces separately and the full
// JSON path through the real dispatcher. It is gated behind VIX_BENCH so a
// normal test run stays fast:
//
//	env VIX_BENCH=1 v -prod -stats test plugin/validate/validate_bench_test.v
fn test_validate_bench() {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	set := new_set({})
	value := BenchSignup{
		name:    'ada'
		email:   'ada@example.com'
		age:     36
		address: BenchAddress{
			city: 'London'
		}
	}
	body_bytes := bench_body.bytes()
	tree := set.required_tree[BenchSignup]()

	// Warm pass builds decoder/cache metadata and ramps the CPU; reported rows
	// are the second pass.
	mut validate_row := bench_validate(set, value, 50_000)
	validate_row = bench_validate(set, value, 50_000)
	println('validate.validate 4-field DTO: ${f64(validate_row.ns) / 50_000:.1f} ns/op, ${f64(validate_row.bytes) / 50_000:.1f} B/op')
	assert validate_row.ok == 50_000

	mut decode_row := bench_decode(50_000)
	decode_row = bench_decode(50_000)
	println('json2.decode 4-field DTO: ${f64(decode_row.ns) / 50_000:.1f} ns/op, ${f64(decode_row.bytes) / 50_000:.1f} B/op')
	assert decode_row.ok == 50_000

	mut scan_row := bench_scan(tree, 50_000)
	scan_row = bench_scan(tree, 50_000)
	println('validate.required-scan 4-field DTO: ${f64(scan_row.ns) / 50_000:.1f} ns/op, ${f64(scan_row.bytes) / 50_000:.1f} B/op')
	assert scan_row.ok == 50_000

	app := vix.new(&BenchState{})
	app.routes(fn [set] (mut r vix.Router) ! {
		r.post('/signup', fn [set] (mut c vix.Ctx) ! {
			user := set.json[BenchSignup](mut c.req)!
			c.resp.text(user.name)
		})!
	})!
	mut client := test.new(app)
	n := 20_000
	bench_loop(mut client, body_bytes, n)
	http_row := bench_loop(mut client, body_bytes, n)
	println('validate.http 4-field DTO: ${f64(http_row.ns) / f64(n):.1f} ns/op, ${f64(http_row.bytes) / f64(n):.1f} B/op')
	assert http_row.ok == n, 'the validation path accepted ${http_row.ok} of ${n} requests'
}

fn bench_validate(set Set, value BenchSignup, n int) BenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut ok := 0
	for _ in 0 .. n {
		set.validate(value) or { continue }
		ok++
	}
	after := gc_heap_usage().total_bytes
	return BenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: u64(after - before)
		ok:    ok
	}
}

fn bench_decode(n int) BenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut ok := 0
	for _ in 0 .. n {
		json2.decode[BenchSignup](bench_body) or { continue }
		ok++
	}
	after := gc_heap_usage().total_bytes
	return BenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: u64(after - before)
		ok:    ok
	}
}

fn bench_scan(tree []RequiredNode, n int) BenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut ok := 0
	for _ in 0 .. n {
		mut scan := JsonTreeScanner{
			body: bench_body
		}
		scan.scan_root(tree)
		if scan.missing.len == 0 {
			ok++
		}
	}
	after := gc_heap_usage().total_bytes
	return BenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: u64(after - before)
		ok:    ok
	}
}

fn bench_loop(mut client test.Client, body_bytes []u8, n int) BenchRow {
	gc_collect()
	before := gc_heap_usage().total_bytes
	sw := time.new_stopwatch()
	mut ok := 0
	for _ in 0 .. n {
		r := client.header(.content_type, 'application/json').body(body_bytes).post('/signup')
		if r.status() == 200 {
			ok++
		}
	}
	after := gc_heap_usage().total_bytes
	return BenchRow{
		ns:    sw.elapsed().nanoseconds()
		bytes: u64(after - before)
		ok:    ok
	}
}
