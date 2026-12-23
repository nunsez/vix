module logger

import encoding.utf8
import io
import json2
import os
import strings
import time
import vix

// LogEntry is one finished request as the logger reports it. `route` is the pattern
// that matched, such as `/api/v1/users/{id}`, and is the key a metric or a trace
// should use: the concrete `path` has one value per request, the pattern has one per
// route. `status` is the status of the answer, `duration` is the time the chain spent
// on the request in nanoseconds, and `request_id` is `''` when the request and the
// response both lack one.
//
// `bytes` is the length of an in-memory body (`Text` or `Bytes`) and `0` for a
// file or a stream, which the middleware does not measure, and for a failed
// request, whose body is the error page the renderer writes after the chain
// returns. `error` is the message of the error the
// chain returned, or the panic message, and `''` on success.
//
// `client_ip` is the address `Request.client_ip` answers: the peer, or the client a
// trusted proxy forwarded. It is `''` when the adapter recorded no peer, which is the
// default of an adapter that would pay a syscall per request for it, so a deployment
// behind a proxy fills it and a direct one needs an adapter that captures the address
// when it accepts the connection. A sink treats the entry as read-only.
pub struct LogEntry {
pub mut:
	method     string
	path       string
	route      string
	status     int
	duration   time.Duration
	request_id string
	client_ip  string
	bytes      int
	error      string
}

// LogSink receives one entry per request and the stream the logger was configured
// with. It is a function, not an interface, so a sink is a closure or a named
// function and nothing else: the middleware holds one value and calls it once per
// request. The entry is valid for the call only, so a sink that keeps it copies it.
// A sink runs on the request path, once per request and concurrently with the other
// requests a worker serves, so a sink that keeps state must guard it. It must not
// panic and reports its own write failures, because a log line that cannot be
// written must not fail the request.
pub type LogSink = fn (e &LogEntry, mut out io.Writer)

// LogOpts configures the logger. Every field has a default, so `new()` is the
// common call and a caller names only the fields it changes.
@[params]
pub struct LogOpts {
pub:
	// out is the stream the built-in sinks write to: stderr by default, like the
	// `log` module of vlib and the framework's own diagnostics. A container or a
	// collector usually wants `os.stdout()` instead.
	//
	// It is written from the goroutine that serves the request, so a writer that
	// keeps state must be safe for concurrent writes: `os.File` is, one `write` per
	// line keeps a line intact, while `io.BufferedWriter` is not and needs a lock.
	// A buffered or batched destination is best owned by a sink that serializes it.
	out io.Writer = os.stderr()
	// sink formats one entry per request. The default writes a single line and
	// `log_json` writes one JSON object; pass a sink to feed a collector, write a
	// file or count instead. A custom sink receives `out` too and may ignore it.
	sink LogSink = log_text
	// request_id_header is the header the request id is read from, the response
	// first and the request second. An empty value reports no id at all.
	request_id_header string = 'X-Request-Id'
}

// new returns a middleware that reports every request that enters the chain it is
// installed in: the method, the concrete path, the matched route pattern, the request
// id, the status of the answer, the duration of the chain, the length of a text body
// and the error message, if any.
//
// The id is the response header first and the request header second, so a middleware
// or a handler that generates an id and writes it to the response is reported with
// the id it advertised, while a request from a proxy that already set the header is
// reported with the proxy's id. The logger never generates one.
//
// Installed with `App.use`, the chain wraps the whole dispatch, so the logger also
// reports a 404, a 405, the automatic `OPTIONS`, a limit rejection and a request
// refused during shutdown. Installed on a group, it sees only the matched routes of
// that group. `App.on_status` is the hook that sees every response in either case.
//
// A panic is logged as a 500 with the panic message and then re-panicked, so the
// framework still renders its own 500 and reports the panic where it always did. The
// frame that catches it costs a few nanoseconds on every request.
//
// A custom `App.error_handler` runs after the chain and may answer with a status other
// than the error's, so the logged status is the error's, not the rendered one;
// `App.on_status` sees the final response.
//
// A handler that returns an error is logged with the status of its `HttpError`, or
// 500 for any other error, and with the error message.
pub fn new(opts LogOpts) vix.Middleware {
	// `isnil` does not see a nil interface, so the zero value is compared with the
	// nil sentinel: a nil writer would otherwise panic inside the first request.
	if opts.out == io.Writer(unsafe { nil }) {
		panic('vix.middleware.logger: LogOpts.out is nil; pass a writer or leave the default')
	}
	emit := opts.sink
	header := opts.request_id_header
	mut out := opts.out
	return vix.middleware(fn [emit, header, mut out] (next vix.Handler) vix.Handler {
		return fn [emit, header, mut out, next] (mut c vix.Ctx) ! {
			start := time.sys_mono_now()
			mut entry := LogEntry{
				method:    c.req.method().str()
				path:      c.req.path()
				client_ip: c.req.client_ip() or { '' }
			}
			// A panic unwinds past a middleware, so without this frame the request that
			// failed hardest would be the one the log never mentions. The frame costs a
			// few nanoseconds (E138), logs the entry as a 500 with the panic message and
			// re-panics, so the framework still renders its own 500 and reports the panic
			// where it always did.
			defer {
				if msg := recover() {
					entry.status = 500
					entry.error = msg
					log_finish(mut entry, c, header, start)
					emit(&entry, mut out)
					panic(msg)
				}
			}
			next(mut c) or {
				entry.status = log_status(err)
				entry.error = err.msg()
				log_finish(mut entry, c, header, start)
				emit(&entry, mut out)
				return err
			}
			entry.status = c.resp.status
			entry.bytes = log_body_bytes(c)
			log_finish(mut entry, c, header, start)
			emit(&entry, mut out)
		}
	})
}

// log_status is the status the renderer will give the error: an `HttpError` carries
// its own, anything else becomes a 500.
fn log_status(err IError) int {
	if err is vix.HttpError {
		return err.status
	}
	return 500
}

// log_body_bytes is the length of an in-memory body. A file and a stream are not
// measured: their size costs a stat or is not known before the first write, and
// the transport may still shorten the body with a HEAD, a range or a 304.
fn log_body_bytes(c &vix.Ctx) int {
	return match c.resp.body {
		vix.Text { c.resp.body.value.len }
		vix.Bytes { c.resp.body_buf.len }
		else { 0 }
	}
}

// log_finish fills the fields that are read after the chain returns, so the success
// path and the error path report the same thing. The route pattern is one of them: a
// global logger runs before the match, so it reads the pattern only after `next`.
fn log_finish(mut entry LogEntry, c &vix.Ctx, header string, start u64) {
	entry.route = c.req.route()
	entry.duration = time.Duration(time.sys_mono_now() - start)
	entry.request_id = log_request_id(c, header)
}

// log_request_id reads the id the response advertises, then the one the request
// arrived with. The request read goes through `raw_header`, so a logger does not
// materialize the header block of a request whose handler reads none.
fn log_request_id(c &vix.Ctx, header string) string {
	if header == '' {
		return ''
	}
	id := c.resp.header_custom(header)
	if id != '' {
		return id
	}
	raw := c.req.raw_header(header)
	if raw.len == 0 {
		return ''
	}
	return raw.bytestr()
}

// log_text is the default sink: one line and its terminator, written to `out`. It is
// public so that a custom sink can combine it with `log_json`, for instance text on
// the terminal and JSON in a file.
pub fn log_text(e &LogEntry, mut out io.Writer) {
	mut sb := strings.new_builder(128)
	log_text_into(e, mut sb)
	sb.write_byte(`\n`)
	out.write(sb) or {}
}

// log_text_line formats one entry as `METHOD PATH STATUS DURATION`, followed by the
// error, the body length, the route pattern, the request id and the client address
// when they exist.
fn log_text_line(e &LogEntry) string {
	mut sb := strings.new_builder(128)
	log_text_into(e, mut sb)
	return sb.str()
}

// log_text_into appends the text line to `sb`. The buffer is sized for a typical
// entry by the caller, so a line does not grow while it is written. A field that
// carries no information is left out: no `error` on success, no `bytes` for a body
// the middleware does not measure, no `ip` when the adapter recorded no peer. The error
// message is quoted like a JSON string, so a message with a newline still leaves one
// line per request.
fn log_text_into(e &LogEntry, mut sb strings.Builder) {
	sb.write_string2(e.method, ' ')
	sb.write_string2(e.path, ' ')
	sb.write_decimal(i64(e.status))
	sb.write_byte(` `)
	sb.write_string(e.duration.str())
	if e.error != '' {
		sb.write_string(' error=')
		log_json_string(e.error, mut sb)
	}
	if e.bytes > 0 {
		sb.write_string(' bytes=')
		sb.write_decimal(i64(e.bytes))
	}
	if e.route != '' {
		sb.write_string2(' route=', e.route)
	}
	if e.request_id != '' {
		sb.write_string2(' id=', e.request_id)
	}
	if e.client_ip != '' {
		sb.write_string2(' ip=', e.client_ip)
	}
}

// log_json is the structured sink: one JSON object and its terminator per request,
// written to `out`, with the timestamp in RFC 3339, the method, the path, the route
// pattern, the request id, the client address, the status, the duration in
// nanoseconds, the body length and the error message. Every key is always present, so
// a collector sees one schema.
// The object is assembled field by field
// rather than by encoding a struct: the struct encoder initializes a field cache on
// its first call, and under `-prealloc` a first call inside a request puts that cache
// in the request arena, which is freed with the response. Encoding a string does not
// touch that cache.
//
//	sink: logger.log_json, out: os.stdout()
pub fn log_json(e &LogEntry, mut out io.Writer) {
	mut sb := strings.new_builder(256)
	log_json_into(e, mut sb)
	sb.write_byte(`\n`)
	out.write(sb) or {}
}

// log_json_line formats one entry as a JSON object. The keys are fixed and grouped by
// what they say — when, what, which request, and how it went — so a log diff stays
// readable. A value goes through
// `log_json_string`, so the line is always a valid JSON document.
fn log_json_line(e &LogEntry) string {
	mut sb := strings.new_builder(256)
	log_json_into(e, mut sb)
	return sb.str()
}

// log_json_into appends the JSON object to `sb`. The buffer is sized for a typical
// entry by the caller, and a string field is appended with `json2.encode_append`
// instead of `json2.encode`, which would allocate its own encoder and copy the
// encoded value into the line.
fn log_json_into(e &LogEntry, mut sb strings.Builder) {
	sb.write_string2('{"time":"', time.utc().format_rfc3339())
	sb.write_string('","method":')
	log_json_string(e.method, mut sb)
	sb.write_string(',"path":')
	log_json_string(e.path, mut sb)
	sb.write_string(',"route":')
	log_json_string(e.route, mut sb)
	sb.write_string(',"request_id":')
	log_json_string(e.request_id, mut sb)
	sb.write_string(',"client_ip":')
	log_json_string(e.client_ip, mut sb)
	sb.write_string(',"status":')
	sb.write_decimal(i64(e.status))
	sb.write_string(',"duration_ns":')
	sb.write_decimal(i64(e.duration))
	sb.write_string(',"bytes":')
	sb.write_decimal(i64(e.bytes))
	sb.write_string(',"error":')
	log_json_string(e.error, mut sb)
	sb.write_byte(`}`)
}

// log_json_string appends one value to the line, encoded as a JSON string. A request
// path and a request id are client data, and a raw request target can carry a byte
// that is not UTF-8 or a WTF-8 surrogate, which `json2` preserves as a lone
// `\ud800`: the first is not a valid document, the second is not a Unicode scalar and
// a strict decoder rejects it. An invalid value is repaired to U+FFFD first, so the
// line always parses.
//
// `json2.encode_append` on a string does not touch the encoder's struct field cache,
// the one that must not be initialized inside a request arena.
fn log_json_string(s string, mut sb strings.Builder) {
	if utf8.validate_str(s) {
		json2.encode_append(s, mut sb)
		return
	}
	json2.encode_append(utf8_replace_invalid(s), mut sb)
}

// utf8_replace_invalid returns `s` with every sequence the decoder cannot read
// replaced by U+FFFD. A valid sequence is copied unchanged, so a repaired value keeps
// the text it can keep.
fn utf8_replace_invalid(s string) string {
	mut sb := strings.Builder{}
	for r in s.runes() {
		sb.write_rune(r)
	}
	return sb.str()
}
