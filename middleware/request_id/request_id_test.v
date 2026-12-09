module request_id

import io
import vix
import vix.middleware.logger
import vix.test

// IdState is the application struct the middleware tests hand to `vix.new`. The
// middleware needs an application to run in and nothing else.
struct IdState {}

// id_app builds an application with the middleware installed globally and four
// routes: one that answers, one that reports the id it sees, one that fails with
// an `HttpError` and one that panics.
fn id_app(opts RequestIdOpts) !&vix.App {
	mw := new(opts)
	app := vix.new(&IdState{})
	app.routes(fn [mw] (mut r vix.Router) ! {
		r.use(mw)
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.get('/see', fn (mut c vix.Ctx) ! {
			c.resp.text(c.resp.header_custom('X-Request-Id'))
		})!
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 418, code: 'teapot', message: 'short and stout')
		})!
		r.get('/panic', fn (mut _ vix.Ctx) ! {
			panic('boom from handler')
		})!
	})!
	return app
}

fn test_a_response_carries_a_generated_id() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	r := client.get('/health')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	id := r.header_custom('X-Request-Id')
	assert id.len == 36, 'expected a UUID, got "${id}"'
	assert id[14] == `7`, 'expected version 7, got "${id}"'
}

fn test_two_requests_get_different_ids() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	first := client.get('/health').header_custom('X-Request-Id')
	second := client.get('/health').header_custom('X-Request-Id')
	assert first != second, 'expected two ids, got "${first}" twice'
	assert first < second, 'expected "${first}" < "${second}"'
}

fn test_an_inbound_id_is_reused() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	r := client.header_custom('X-Request-Id', 'proxy-42').get('/health')
	assert r.header_custom('X-Request-Id') == 'proxy-42', 'expected "proxy-42", got "${r.header_custom('X-Request-Id')}"'
}

fn test_force_replaces_an_inbound_id() {
	app := id_app(RequestIdOpts{ force: true })!
	mut client := test.new(app)
	r := client.header_custom('X-Request-Id', 'proxy-42').get('/health')
	id := r.header_custom('X-Request-Id')
	assert id != 'proxy-42', 'expected a generated id, got "${id}"'
	assert id.len == 36, 'expected a UUID, got "${id}"'
}

fn test_the_handler_sees_the_id() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	r := client.get('/see')
	id := r.header_custom('X-Request-Id')
	assert r.text() == id, 'expected the handler to see "${id}", got "${r.text()}"'
}

fn test_the_id_survives_an_error_response() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	r := client.get('/boom')
	assert r.status() == 418, 'expected 418, got ${r.status()}'
	id := r.header_custom('X-Request-Id')
	assert id.len == 36, 'expected the id on an error response, got "${id}"'
}

fn test_the_id_survives_a_panic() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	r := client.get('/panic')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	id := r.header_custom('X-Request-Id')
	assert id.len == 36, 'expected the id on a 500, got "${id}"'
}

struct BadId {
	inbound string
}

const bad_ids = [
	BadId{'two words'},
	BadId{'tab\there'},
]

fn test_an_invalid_inbound_id_is_replaced() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	mut cases := bad_ids.clone()
	cases << BadId{'a'.repeat(max_id_len + 1)}
	for case in cases {
		r := client.header_custom('X-Request-Id', case.inbound).get('/health')
		id := r.header_custom('X-Request-Id')
		assert id != case.inbound, 'expected a generated id for "${case.inbound}", got it back'
		assert id.len == 36, 'expected a UUID for "${case.inbound}", got "${id}"'
	}
}

fn test_the_header_name_is_configurable() {
	app := id_app(RequestIdOpts{ header: 'X-Trace-Id' })!
	mut client := test.new(app)
	r := client.header_custom('X-Trace-Id', 'trace-7').get('/health')
	assert r.header_custom('X-Trace-Id') == 'trace-7', 'expected "trace-7", got "${r.header_custom('X-Trace-Id')}"'
	assert r.header_custom('X-Request-Id') == '', 'expected no default header, got "${r.header_custom('X-Request-Id')}"'
}

fn test_a_request_that_matches_no_route_has_no_id() {
	app := id_app(RequestIdOpts{})!
	mut client := test.new(app)
	r := client.get('/missing')
	assert r.status() == 404, 'expected 404, got ${r.status()}'
	assert r.header_custom('X-Request-Id') == '', 'expected no id outside the chain, got "${r.header_custom('X-Request-Id')}"'
}

fn test_a_bad_header_name_is_rejected() {
	assert rejects(RequestIdOpts{ header: '' }), 'expected a panic for an empty header name'
	assert rejects(RequestIdOpts{ header: 'X Trace' }), 'expected a panic for a name with a space'
	// A name the writer drops or repurposes would leave every response without an
	// id, so it is a startup error and not a silent no-op.
	assert rejects(RequestIdOpts{ header: 'Content-Length' }), 'expected a panic for a transport header'
	assert rejects(RequestIdOpts{ header: 'Content-Type' }), 'expected a panic for the content type'
}

// IdRecorder keeps the request id of every entry the logger reports.
struct IdRecorder {
mut:
	ids []string
}

fn (mut r IdRecorder) record(id string) {
	r.ids << id
}

fn recorder_sink(rec &IdRecorder) logger.LogSink {
	return fn [rec] (e &logger.LogEntry, mut _ io.Writer) {
		rec.record(e.request_id)
	}
}

fn test_the_logger_reports_the_generated_id() {
	rec := &IdRecorder{}
	log := logger.new(sink: recorder_sink(rec))
	mw := new()
	app := vix.new(&IdState{})
	app.routes(fn [log, mw] (mut r vix.Router) ! {
		r.use(log)
		r.use(mw)
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 418, code: 'teapot', message: 'short and stout')
		})!
	}) or { panic(err.msg()) }
	mut client := test.new(app)
	ok := client.get('/health')
	boom := client.get('/boom')
	assert rec.ids.len == 2, 'expected two entries, got ${rec.ids.len}'
	assert rec.ids[0] == ok.header_custom('X-Request-Id'), 'expected the response id in the log, got "${rec.ids[0]}"'
	assert rec.ids[1] == boom.header_custom('X-Request-Id'), 'expected the response id on a 418, got "${rec.ids[1]}"'
}

fn test_the_id_survives_a_custom_error_handler() {
	mw := new()
	app := vix.new(&IdState{})
	app.error_handler(fn (mut c vix.Ctx, err IError) {
		c.render_error(err)
		c.resp.append_header(.cache_control, 'no-store') or {}
	})
	app.routes(fn [mw] (mut r vix.Router) ! {
		r.use(mw)
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 418, code: 'teapot', message: 'short and stout')
		})!
	}) or { panic(err.msg()) }
	mut client := test.new(app)
	r := client.get('/boom')
	assert r.status() == 418, 'expected 418, got ${r.status()}'
	assert r.header_custom('X-Request-Id').len == 36, 'expected the id through the hook, got "${r.header_custom('X-Request-Id')}"'
	assert r.header_custom('Cache-Control') == 'no-store', 'expected the hook header, got "${r.header_custom('Cache-Control')}"'
}

fn test_on_status_sees_the_id_on_an_error() {
	mw := new()
	app := vix.new(&IdState{})
	app.on_status(fn (mut c vix.Ctx) {
		c.resp.append_header_custom('X-Seen', c.resp.header_custom('X-Request-Id')) or {}
	})
	app.routes(fn [mw] (mut r vix.Router) ! {
		r.use(mw)
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 500, code: 'internal', message: 'boom')
		})!
	}) or { panic(err.msg()) }
	mut client := test.new(app)
	r := client.get('/boom')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.header_custom('X-Seen') == r.header_custom('X-Request-Id'), 'expected the hook to see the id'
	assert r.header_custom('X-Seen').len == 36, 'expected the id, got "${r.header_custom('X-Seen')}"'
}

// rejects reports whether `new` panics for these options. `recover()` must be
// called directly in a defer block, and a function that recovers returns the zero
// value of its result type, so the answer travels through a pointer.
fn rejects(opts RequestIdOpts) bool {
	mut panicked := false
	panics(&panicked, fn [opts] () {
		new(opts)
	})
	return panicked
}

fn panics(out &bool, f fn ()) {
	defer {
		if _ := recover() {
			unsafe {
				*out = true
			}
		}
	}
	f()
}
