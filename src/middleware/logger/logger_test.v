module logger

import encoding.utf8
import io
import json2
import vix
import vix.test
import time

// LogState is the application struct the logger tests hand to `vix.new`. The
// middleware needs an application to run in and nothing else.
struct LogState {}

// LogRecorder is the test sink: it keeps every entry the logger reports, so a test
// asserts on the fields instead of on a line of text.
struct LogRecorder {
mut:
	entries []LogEntry
}

fn (mut r LogRecorder) record(e &LogEntry) {
	r.entries << *e
}

// recording_sink is the sink a test passes in. The recorder is captured by value
// through a pointer, so the entry list outlives the request.
fn recording_sink(rec &LogRecorder) LogSink {
	return fn [rec] (e &LogEntry, mut _ io.Writer) {
		rec.record(e)
	}
}

// logger_app builds an application with the logger installed globally and four
// routes: a static one, a parameterised one that answers 201, one that fails with an
// `HttpError` and one that fails with a plain error.
fn logger_app(rec &LogRecorder, header string) !&vix.App {
	mw := new(sink: recording_sink(rec), request_id_header: header)
	app := vix.new(&LogState{})
	app.use(mw)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.post('/view', fn (mut c vix.Ctx) ! {
			body := c.req.body_bytes()!
			c.resp.bytes_view(body)
		})!
		r.get('/users/{id}', fn (mut c vix.Ctx) ! {
			c.resp.status = 201
			c.resp.text(c.req.param('id'))
		})!
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 418, code: 'teapot', message: 'short and stout')
		})!
		r.get('/plain', fn (mut _ vix.Ctx) ! {
			return error('plain failure')
		})!
		r.get('/echo-id', fn (mut c vix.Ctx) ! {
			c.resp.append_header_custom('X-Request-Id', 'generated-1')!
			c.resp.text('ok')
		})!
		r.get('/panic', fn (mut _ vix.Ctx) ! {
			panic('boom from handler')
		})!
		r.get('/echo-id-boom', fn (mut c vix.Ctx) ! {
			c.resp.append_header_custom('X-Request-Id', 'generated-2')!
			return vix.fail(status: 503, code: 'unavailable', message: 'try later')
		})!
	})!
	return app
}

fn test_a_request_is_reported_with_its_route_pattern() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	r := client.get('/users/42')
	assert r.status() == 201, 'expected 201, got ${r.status()}'
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	e := rec.entries[0]
	assert e.method == 'GET', 'expected GET, got "${e.method}"'
	assert e.path == '/users/42', 'expected the concrete path, got "${e.path}"'
	assert e.route == '/users/{id}', 'expected the route pattern, got "${e.route}"'
	assert e.status == 201, 'expected the handler status, got ${e.status}'
	assert e.duration > 0, 'expected a measured duration, got ${e.duration}'
	assert e.request_id == '', 'expected no id, got "${e.request_id}"'
}

// The address is the value `Request.client_ip` answers, so the logger shows the
// client behind a trusted proxy and no address at all when the adapter recorded no
// peer.
fn test_the_client_address_comes_from_a_trusted_proxy() {
	rec := &LogRecorder{}
	mut app := logger_app(rec, '')!
	app.configure(trusted_proxy: ['127.0.0.1/32'])
	mut client := test.new(app)
	client.peer('127.0.0.1').header_custom('X-Forwarded-For', '198.51.100.4').get('/health')
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].client_ip == '198.51.100.4', 'expected the forwarded client, got "${rec.entries[0].client_ip}"'
}

fn test_the_peer_is_the_address_when_the_chain_is_empty() {
	rec := &LogRecorder{}
	mut app := logger_app(rec, '')!
	app.configure(trusted_proxy: ['127.0.0.1/32'])
	mut client := test.new(app)
	client.peer('127.0.0.1').get('/health')
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].client_ip == '127.0.0.1', 'expected the peer, got "${rec.entries[0].client_ip}"'
}

fn test_no_peer_reports_no_address() {
	rec := &LogRecorder{}
	app := logger_app(rec, '')!
	mut client := test.new(app)
	client.header_custom('X-Forwarded-For', '198.51.100.4').get('/health')
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].client_ip == '', 'expected no address, got "${rec.entries[0].client_ip}"'
}

fn test_the_request_id_comes_from_the_request_header() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	client.header_custom('X-Request-Id', 'req-1').get('/health')
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].request_id == 'req-1', 'expected "req-1", got "${rec.entries[0].request_id}"'
}

fn test_the_response_id_wins_over_the_request_id() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	client.header_custom('X-Request-Id', 'req-1').get('/echo-id')
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].request_id == 'generated-1', 'expected the response id, got "${rec.entries[0].request_id}"'
}

fn test_an_empty_header_name_reports_no_id() {
	rec := &LogRecorder{}
	app := logger_app(rec, '')!
	mut client := test.new(app)
	client.header_custom('X-Request-Id', 'req-1').get('/health')
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].request_id == '', 'expected no id, got "${rec.entries[0].request_id}"'
}

fn test_a_failing_handler_is_reported_with_its_rendered_status() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	boom := client.get('/boom')
	assert boom.status() == 418, 'expected 418, got ${boom.status()}'
	plain := client.get('/plain')
	assert plain.status() == 500, 'expected 500, got ${plain.status()}'
	assert rec.entries.len == 2, 'expected two entries, got ${rec.entries.len}'
	assert rec.entries[0].status == 418, 'expected the HttpError status, got ${rec.entries[0].status}'
	assert rec.entries[1].status == 500, 'expected 500 for a plain error, got ${rec.entries[1].status}'
}

fn test_a_404_is_reported_with_its_status() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	r := client.get('/missing')
	assert r.status() == 404, 'expected 404, got ${r.status()}'
	assert rec.entries.len == 1, 'expected one entry for a 404, got ${rec.entries.len}'
	assert rec.entries[0].status == 404, 'expected 404, got ${rec.entries[0].status}'
	assert rec.entries[0].route == '', 'expected no pattern for a 404, got "${rec.entries[0].route}"'
	assert rec.entries[0].error.contains('no route'), 'expected the renderer message, got "${rec.entries[0].error}"'
}

// LogLine is the decoded form of `log_json_line`, so a test proves the output is valid
// JSON with the expected keys instead of matching a string byte for byte.
struct LogLine {
	time        string
	method      string
	path        string
	route       string
	status      int
	duration_ns i64
	request_id  string
	client_ip   string
	bytes       int
	error       string
}

fn test_log_json_writes_one_object_with_every_key() {
	line := log_json_line(&LogEntry{
		method:     'POST'
		path:       '/users/42'
		route:      '/users/{id}'
		status:     201
		duration:   1250
		request_id: 'req-7'
		client_ip:  '203.0.113.7'
	})
	decoded := json2.decode[LogLine](line)!
	assert decoded.method == 'POST', 'expected POST, got "${decoded.method}"'
	assert decoded.path == '/users/42', 'expected the path, got "${decoded.path}"'
	assert decoded.route == '/users/{id}', 'expected the pattern, got "${decoded.route}"'
	assert decoded.status == 201, 'expected 201, got ${decoded.status}'
	assert decoded.duration_ns == 1250, 'expected 1250 ns, got ${decoded.duration_ns}'
	assert decoded.request_id == 'req-7', 'expected "req-7", got "${decoded.request_id}"'
	assert decoded.client_ip == '203.0.113.7', 'expected the address, got "${decoded.client_ip}"'
	assert decoded.time.ends_with('Z'), 'expected an RFC 3339 UTC timestamp, got "${decoded.time}"'
	assert decoded.bytes == 0, 'expected no bytes, got ${decoded.bytes}'
	assert decoded.error == '', 'expected no error, got "${decoded.error}"'
	assert line.contains('"bytes":0') && line.contains('"error":""'), 'expected both keys present, got "${line}"'
}

fn test_log_json_escapes_client_data() {
	path := '/a"b\\c\td\x01é'
	line := log_json_line(&LogEntry{
		path: path
	})
	decoded := json2.decode[LogLine](line)!
	assert decoded.path == path, 'expected the path to round-trip, got "${decoded.path}"'
	assert line.contains('\\u0001'), 'expected the control byte escaped, got "${line}"'
}

fn test_log_json_repairs_invalid_utf8() {
	// A raw request target can carry a byte that is not UTF-8 and a WTF-8 surrogate,
	// which `json2` would keep as a lone `\ud800`. The first breaks the document, the
	// second breaks a strict decoder, so both become U+FFFD.
	line := log_json_line(&LogEntry{
		path: '/a\xffb\xed\xa0\x80'
	})
	assert utf8.validate_str(line), 'expected a valid UTF-8 line, got "${line.bytes().hex()}"'
	assert !line.contains('\\ud800'), 'expected no lone surrogate, got "${line}"'
	decoded := json2.decode[LogLine](line)!
	assert decoded.path == '/a\ufffdb\ufffd\ufffd\ufffd', 'expected the bytes repaired, got "${decoded.path}"'
}

fn test_log_json_keeps_an_empty_request_id() {
	line := log_json_line(&LogEntry{
		path: '/health'
	})
	assert line.contains('"request_id":""'), 'expected the key to stay, got "${line}"'
}

// LogBuffer is the test stream: it keeps the bytes a sink wrote, so a test asserts on
// what the logger produced for the stream it was given.
struct LogBuffer {
mut:
	buf []u8
}

fn (mut b LogBuffer) write(data []u8) !int {
	b.buf << data
	return data.len
}

fn test_out_is_the_stream_the_sink_writes_to() {
	mut out := LogBuffer{}
	mw := new(sink: log_json, out: &out)
	app := vix.new(&LogState{})
	app.use(mw)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	client.get('/health')
	assert out.buf.len > 0, 'expected the sink to write to the configured stream'
	assert out.buf.last() == `\n`, 'expected the line to end with a newline'
	decoded := json2.decode[LogLine](out.buf.bytestr())!
	assert decoded.path == '/health', 'expected the path in the stream, got "${decoded.path}"'
	assert decoded.status == 200, 'expected 200, got ${decoded.status}'
}

fn test_a_custom_sink_can_split_formats_between_streams() {
	mut text_out := &LogBuffer{}
	mut json_out := &LogBuffer{}
	split := fn [mut text_out, mut json_out] (e &LogEntry, mut _ io.Writer) {
		log_text(e, mut text_out)
		log_json(e, mut json_out)
	}
	mw := new(sink: split)
	app := vix.new(&LogState{})
	app.use(mw)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	client.get('/health')
	assert text_out.buf.len > 0, 'expected the text sink to write'
	assert text_out.buf.bytestr().starts_with('GET /health 200 '), 'expected a text line, got "${text_out.buf.bytestr()}"'
	decoded := json2.decode[LogLine](json_out.buf.bytestr())!
	assert decoded.path == '/health', 'expected a JSON line, got "${json_out.buf.bytestr()}"'
}

fn test_a_successful_request_reports_the_body_length() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	client.get('/health')
	client.get('/users/42')
	assert rec.entries.len == 2, 'expected two entries, got ${rec.entries.len}'
	assert rec.entries[0].bytes == 2, 'expected the length of "ok", got ${rec.entries[0].bytes}'
	assert rec.entries[1].bytes == 2, 'expected the length of "42", got ${rec.entries[1].bytes}'
	assert rec.entries[0].error == '', 'expected no error on success, got "${rec.entries[0].error}"'
}

fn test_logger_reports_the_length_of_a_borrowed_bytes_view() {
	rec := &LogRecorder{}
	app := logger_app(rec, '')!
	mut client := test.new(app)
	r := client.body('borrowed-body'.bytes()).post('/view')
	assert r.status() == 200
	assert r.text() == 'borrowed-body'
	assert rec.entries.len == 1
	assert rec.entries[0].bytes == 'borrowed-body'.len
}

fn test_a_failed_request_reports_the_error_and_no_bytes() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	client.get('/boom')
	client.get('/plain')
	assert rec.entries.len == 2, 'expected two entries, got ${rec.entries.len}'
	assert rec.entries[0].error == 'short and stout', 'expected the HttpError message, got "${rec.entries[0].error}"'
	assert rec.entries[1].error == 'plain failure', 'expected the plain error message, got "${rec.entries[1].error}"'
	assert rec.entries[0].bytes == 0, 'expected no bytes for a failed request, got ${rec.entries[0].bytes}'
}

fn test_the_request_id_survives_a_failed_request() {
	// The renderer clears the response headers, but it runs after the chain returns, so
	// a middleware or a handler that advertised an id before failing is still reported
	// with it.
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	r := client.get('/echo-id-boom')
	assert r.status() == 503, 'expected 503, got ${r.status()}'
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	assert rec.entries[0].request_id == 'generated-2', 'expected the response id, got "${rec.entries[0].request_id}"'
	assert rec.entries[0].status == 503, 'expected 503, got ${rec.entries[0].status}'
	assert rec.entries[0].error == 'try later', 'expected the message, got "${rec.entries[0].error}"'
}

fn test_an_absent_request_id_allocates_nothing() {
	c := &vix.Ctx{}
	log_request_id(c, 'X-Request-Id')
	if gc_heap_usage().total_bytes == 0 {
		eprintln('skipping: the heap is not accounted in this build')
		return
	}
	before := gc_heap_usage().total_bytes
	mut sink := 0
	for _ in 0 .. 1000 {
		sink += log_request_id(c, 'X-Request-Id').len
	}
	after := gc_heap_usage().total_bytes
	assert sink == 0
	assert after == before, 'an absent request id allocated ${after - before} bytes'
}

fn test_log_text_line_omits_the_fields_that_carry_nothing() {
	line := log_text_line(&LogEntry{
		method:   'GET'
		path:     '/health'
		status:   200
		duration: 1250
	})
	expected := 'GET /health 200 ${time.Duration(1250).str()}'
	assert line == expected, 'expected "${expected}", got "${line}"'
}

fn test_log_text_line_carries_the_error_bytes_route_and_id() {
	line := log_text_line(&LogEntry{
		method:     'GET'
		path:       '/users/42'
		route:      '/users/{id}'
		status:     500
		duration:   1250
		request_id: 'req-7'
		client_ip:  '203.0.113.7'
		bytes:      42
		error:      'db down\nretry'
	})
	expected := 'GET /users/42 500 ${time.Duration(1250).str()} error="db down\\nretry" bytes=42 route=/users/{id} id=req-7 ip=203.0.113.7'
	assert line == expected, 'expected "${expected}", got "${line}"'
	assert line.count('\n') == 0, 'expected the message quoted on one line, got "${line}"'
}

// PanicCapture keeps the message a recovered panic carried, because a closure cannot
// write to a captured string.
struct PanicCapture {
mut:
	message string
}

fn test_a_nil_out_is_a_programming_error() {
	mut captured := &PanicCapture{}
	catch_panic := fn [mut captured] () {
		defer {
			if msg := recover() {
				captured.message = msg
			}
		}
		new(out: io.Writer(unsafe { nil }))
	}
	catch_panic()
	assert captured.message.contains('LogOpts.out is nil'), 'expected a panic, got "${captured.message}"'
}

fn test_a_panicking_handler_is_reported_and_still_rendered() {
	rec := &LogRecorder{}
	app := logger_app(rec, 'X-Request-Id')!
	mut client := test.new(app)
	r := client.get('/panic')
	assert r.status() == 500, 'expected the framework to render a 500, got ${r.status()}'
	assert rec.entries.len == 1, 'expected one entry, got ${rec.entries.len}'
	e := rec.entries[0]
	assert e.status == 500, 'expected 500, got ${e.status}'
	assert e.error.contains('boom from handler'), 'expected the panic message, got "${e.error}"'
	assert e.path == '/panic', 'expected the path, got "${e.path}"'
	assert e.duration > 0, 'expected a measured duration, got ${e.duration}'
}
