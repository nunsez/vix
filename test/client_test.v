module test

import io
import vix

// State is the app struct of this file: the handlers only read the request, so
// it carries no data and exists to satisfy `vix.new`.
@[heap]
struct State {}

// User is the JSON body the typed test decodes.
struct User {
	name string
}

// fixture returns an application with one route per shape a test needs.
fn fixture() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello')
		})!
		r.get('/query', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.query('page'))
		})!
		r.post('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.post('/typed', fn (mut c vix.Ctx) ! {
			c.resp.status(201)
			c.resp.json(User{
				name: 'ada'
			})
		})!
		r.post('/raw', fn (mut c vix.Ctx) ! {
			c.resp.text('${c.req.body_str()!.len}')
		})!
		r.get('/file', fn (mut c vix.Ctx) ! {
			c.resp.file('/dev/null')
		})!
		r.get('/echo-headers', fn (mut c vix.Ctx) ! {
			c.resp.text('${c.req.header_custom('X-Test')}|${c.req.cookie('session')}')
		})!
		r.get('/cookies', fn (mut c vix.Ctx) ! {
			c.resp.append_header(.set_cookie, 'a=1')!
			c.resp.append_header(.set_cookie, 'b=2')!
			c.resp.text('two')
		})!
		r.get('/events', fn (mut c vix.Ctx) ! {
			c.resp.sse(fn (mut w io.Writer) ! {
				w.write('data: one\n\n'.bytes())!
				w.write('data: two\n\n'.bytes())!
			})!
		})!
	})!
	return app
}

fn test_a_request_reaches_the_handler() {
	mut c := new(fixture()!)
	r := c.get('/hello')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.text() == 'hello', r.text()
}

fn test_the_query_is_split_from_the_path() {
	mut c := new(fixture()!)
	r := c.get('/query?page=2')
	assert r.text() == '2', 'expected the query value, got "${r.text()}"'
	// A target without a query still matches, and the value is empty.
	assert c.get('/query').text() == ''
}

fn test_a_json_body_reaches_the_handler() {
	mut c := new(fixture()!)
	r := c.json(User{
		name: 'grace'
	}).post('/echo')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.text().contains('grace'), r.text()
}

fn test_a_form_body_is_encoded() {
	mut c := new(fixture()!)
	r := c.form({
		'name': 'ada lovelace'
	}).post('/echo')
	assert r.text() == 'name=ada%20lovelace', r.text()
}

fn test_a_raw_body_reaches_the_handler() {
	mut c := new(fixture()!)
	assert c.body('abcdef'.bytes()).post('/raw').text() == '6'
	// A body from `json` is replaced by a raw one, not appended to.
	assert c.json(User{
		name: 'ada'
	}).body('ab'.bytes()).post('/raw').text() == '2'
}

fn test_a_streamed_body_reaches_the_handler_in_pieces() {
	mut c := new(fixture()!)
	// The same body, delivered two bytes at a time: the handler reads the same
	// string a buffered adapter would hand it.
	assert c.body('abcdef'.bytes()).stream_body(2).post('/echo').text() == 'abcdef'
	// The option belongs to one request.
	assert c.body('xy'.bytes()).post('/echo').text() == 'xy'
}

fn test_a_file_body_is_visible_in_the_raw_response() {
	mut c := new(fixture()!)
	r := c.get('/file')
	// `text()` is empty for a file; the variant is what a static-file test checks.
	assert r.text() == ''
	// The builder sets the guessed type, so the in-process response and the adapter
	// agree on the header.
	assert r.header(.content_type) == 'application/octet-stream', r.header(.content_type)
	match r.raw().body {
		vix.File {
			assert r.raw().body.path == '/dev/null', r.raw().body.path
		}
		else {
			assert false, 'expected a file body'
		}
	}
}

fn test_a_request_header_and_a_cookie_reach_the_handler() {
	mut c := new(fixture()!)
	r := c.header_custom('X-Test', 'yes').cookie('session', 'abc').get('/echo-headers')
	assert r.text() == 'yes|abc', 'expected the header and the cookie, got "${r.text()}"'
}

fn test_a_response_header_is_found_in_any_case() {
	mut c := new(fixture()!)
	r := c.post('/typed')
	assert r.status() == 201, 'expected 201, got ${r.status()}'
	assert r.header(.content_type).starts_with('application/json'), r.header(.content_type)
	assert r.has_header(.content_type)
	assert !r.has_header_custom('X-Missing')
}

fn test_repeated_response_headers_are_all_readable() {
	mut c := new(fixture()!)
	r := c.get('/cookies')
	assert r.header_values(.set_cookie) == ['a=1', 'b=2'], r.header_values(.set_cookie).str()
	// The custom reader folds the name, so it returns what the enum reader returns.
	folded := r.header_values_custom('set-cookie')
	assert folded == r.header_values(.set_cookie), folded.str()
	assert r.header(.set_cookie) == 'a=1', 'the single-value reader returns the first'
}

fn test_a_stream_body_is_runnable_without_a_socket() {
	mut c := new(fixture()!)
	r := c.get('/events')
	assert r.header(.content_type) == 'text/event-stream', r.header(.content_type)
	assert r.stream()! == 'data: one\n\ndata: two\n\n'
	// A body that is not a stream has nothing to run.
	assert c.get('/hello').stream()! == ''
}

fn test_json_decodes_the_response_body() {
	mut c := new(fixture()!)
	user := c.post('/typed').json[User]()!
	assert user.name == 'ada', user.name
}

fn test_a_miss_and_a_wrong_method_are_rendered() {
	mut c := new(fixture()!)
	assert c.get('/nope').status() == 404
	assert c.post('/hello').status() == 405
	assert c.post('/hello').header(.allow) == 'GET, OPTIONS'
}

fn test_the_client_resets_between_requests() {
	mut c := new(fixture()!)
	c.header_custom('X-Test', 'first').get('/hello')
	// Neither the header nor a body may leak into the next request.
	r := c.get('/echo-headers')
	assert r.text() == '|', 'expected an empty header and cookie, got "${r.text()}"'
}

// heap_is_accounted asks the heap whether an allocation measurement is
// meaningful: `-gc none` and `-prealloc` report 0 bytes, so the reuse test would
// pass without proving anything.
fn heap_is_accounted() bool {
	return gc_heap_usage().heap_size > 0
}

fn test_ten_thousand_requests_do_not_grow_the_heap() {
	if !heap_is_accounted() {
		eprintln('skipping: the heap is not accounted in this build')
		return
	}
	mut c := new(fixture()!)
	for _ in 0 .. 1_000 {
		c.get('/query?page=2')
	}
	// Collect what the warmup and the tests before this one left behind, so the
	// baseline is the steady state of the collector and not the garbage of the
	// whole file.
	gc_collect()
	// Two equal batches after the warmup. A per-request leak grows the second
	// batch as much as the first; the collector settling shows up as a large
	// first batch and a flat or negative second one — measured 667 KB then
	// -465 KB in a dev build, 774 KB then -365 KB under `-prod`.
	start := gc_memory_use()
	for _ in 0 .. 5_000 {
		c.get('/query?page=2')
	}
	mid := gc_memory_use()
	for _ in 0 .. 5_000 {
		c.get('/query?page=2')
	}
	last := gc_memory_use()
	// `gc_memory_use` returns uint, so the difference is taken in int.
	settled := int(mid) - int(start)
	steady := int(last) - int(mid)
	// 256 KB over 5 000 requests still catches a leak of 52 bytes per request.
	assert steady < 256 * 1024, 'the heap grew by ${steady} bytes in the second 5 000 requests (first batch ${settled})'
}
