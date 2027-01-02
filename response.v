module vix

import io
import json2
import strings
import vix.internal.http as ihttp

// Response is the output half of a `Ctx`: the status, the default content type,
// the body and the raw response header block. A handler writes it through
// `c.resp`, and the adapter serializes it after the chain returns, so a middleware may
// add a header before or after `next`.
pub struct Response {
pub mut:
	// headers is the raw response header block, "Name: value\r\n" lines. The
	// adapter owns the buffer and reuses it across requests; the core only appends
	// to it.
	headers      []u8
	content_type string
	body         Body
	status       int = 200
	// body_buf is the reusable buffer of a `Bytes` body. A context reuses it across
	// requests, so a body built per request allocates only when it outgrows the
	// capacity; the adapter seeds and stores it with the header block.
	body_buf []u8
mut:
	// content_type_set is true once a handler wrote a `Content-Type` header, so
	// the adapter can tell an explicit header from the body's default.
	content_type_set bool
	// takeover records that the handler took the connection away from the
	// adapter. The enum fills the padding next to `content_type_set`.
	takeover Takeover
	// committed is the length of `headers` that survives an error render: the
	// renderer trims the block back to it, so a header written before the last
	// `commit()` is kept while everything the failed handler wrote is dropped.
	committed int
}

// reset drops the response of the previous request: the header block, the body,
// the status and the explicit-content-type flag. Both buffers are kept, so a
// reused `Ctx` stops allocating once they have grown.
fn (mut c Response) reset() {
	c.headers.clear()
	c.body_buf.clear()
	c.status = 200
	c.content_type = ''
	c.body = Text{}
	c.content_type_set = false
	c.takeover = .none
	c.committed = 0
}

// Reply is a snapshot of the response a chain produced: the status, the default
// content type and the body. A handler does not return it — it fills in `Ctx` —
// and the type exists so `App.serve` and the in-process client can hand a
// finished answer to a test without exposing the context. The fields are ordered
// so a literal reads positionally: `Reply{201, 'text/plain; charset=utf-8', body}`.
pub struct Reply {
pub mut:
	status       int = 200
	content_type string
	body         Body
}

// Body is the response payload. The first variant is the zero value, so a
// Reply without an explicit body carries an empty text body.
pub type Body = Text | Bytes | BytesView | File | Stream

// Text is a response body held in memory.
pub struct Text {
pub:
	value string
}

// Bytes is an in-memory response body held in the response's reusable byte
// buffer. Build it with `Response.bytes`, `Response.html_bytes` or
// `Response.json`; the buffer is kept across requests by a reused context.
pub struct Bytes {}

// BytesView is an in-memory response body borrowed from the request or another
// request-scoped buffer. Build it with `Response.bytes_view`; the bytes must stay
// valid until the adapter has serialized the response, and the adapter sends them
// directly or copies them into its own output buffer before returning to the event
// loop. The variant carries its pointer and length itself, so the response needs
// no side field and an invalid view cannot be built by setting public fields.
pub struct BytesView {
	// data points to the borrowed bytes.
	data &u8 = unsafe { nil }
	// len is the borrowed byte count.
	len int
}

// bytes returns the borrowed bytes of the view. The slice is valid only for the
// request; callers must not retain it after the response is serialized.
pub fn (v BytesView) bytes() []u8 {
	if v.len == 0 {
		return []u8{}
	}
	return unsafe { v.data.vbytes(v.len) }
}

// File is a response body read from disk by the adapter. `range` selects the
// bytes of the file the response serves; the zero `FileRange` is the whole
// file. The content type is guessed from the extension; set a `Content-Type`
// header to override it.
pub struct File {
pub:
	path  string
	range FileRange
}

// FileRange selects the bytes of a `File` body. `offset` is the first byte and
// `length` is how many bytes to send; `length == -1` means to the end of the
// file. The zero value selects the whole file.
pub struct FileRange {
pub:
	offset i64
	length i64 = -1
}

// Stream is a response body produced after the headers are written. The body
// carries no content type: set a `Content-Type` header before the stream
// starts, and the adapter writes `application/octet-stream` when none is set.
// The status is written with the headers, so a middleware can still change it while it
// holds the response and a change after the stream starts is lost. The adapter
// supplies the writer and frames the body.
pub struct Stream {
pub:
	produce StreamProducer = unsafe { nil }
}

// StreamProducer writes the body of a `Stream` response after the head has been
// sent, into the writer the adapter supplies. Returning ends the body. Returning
// an error or panicking closes the connection without the end of the body,
// because a half-written body cannot be recovered; a producer must return as soon
// as `write` fails, which is how it learns that the client is gone.
//
// `io.Writer` is the contract, so a producer can hand the body to anything the
// standard library writes to: `io.cp` streams a file without loading it, and
// `io.MultiWriter` tees the body somewhere else. The writer an adapter supplies
// writes everything or returns an error, so a producer does not have to check the
// count `write` returns.
pub type StreamProducer = fn (mut w io.Writer) !

// BytesProducer writes an in-memory response body into the response's reusable
// byte buffer. Returning ends the body; an error is returned to the handler.
pub type BytesProducer = fn (mut out []u8) !

// SSEProducer writes the events of an event-stream response. It receives the
// framing writer, so every event and every comment is one whole line block and a
// payload cannot break the format. `Response.sse_events` is the builder that
// hands it one; a producer that needs raw bytes uses `Response.sse`.
pub type SSEProducer = fn (mut s SSESender) !

// SameSite is the `SameSite` cookie attribute. `none` means the attribute value
// `None` — the cookie is sent on cross-site requests and must be `Secure`. The
// zero value is `lax`, which is also the default: vix writes the attribute
// explicitly, so no cookie relies on the browser's own default.
pub enum SameSite {
	lax
	strict
	none
}

// The content types stay private: no other module needs these exact values. The
// error renderer writes `application/problem+json`, and the static middleware
// owns its extension-to-mime table.
const content_type_text = 'text/plain; charset=utf-8'
const content_type_html = 'text/html; charset=utf-8'
const content_type_json = 'application/json; charset=utf-8'
const content_type_events = 'text/event-stream'

// status sets the response status. The zero value is 200, so a handler that
// answers with the default never calls it.
pub fn (mut c Response) status(code int) {
	c.status = code
}

// json sets the body to `v` encoded with `json2` and the content type to JSON.
// The encoder writes directly into the response's reusable byte buffer, so no
// intermediate string is built. The encoder never fails: a value it cannot
// represent is written as `null`.
//
//	c.resp.status(201)
//	c.resp.json(user)
pub fn (mut c Response) json[T](v T) {
	c.body_buf.clear()
	json2.encode_append[T](v, mut c.body_buf)
	c.body = Bytes{}
	c.content_type = content_type_json
}

// bytes_view sets the body from bytes borrowed for this request, without copying
// them into the response buffer. The bytes must stay valid until the adapter has
// serialized the response (request-scoped bytes such as `c.req.body_bytes()` are
// the intended source): the adapter sends the head and body together when the
// socket accepts them and copies the remainder into its own buffer if the write is
// partial or would block. A handler must not retain `data` after returning.
//
// The content type is `application/octet-stream` unless a `Content-Type` header
// is set.
//
//	c.resp.bytes_view(c.req.body_bytes()!)
pub fn (mut c Response) bytes_view(data []u8) {
	c.body = BytesView{
		data: if data.len > 0 { data.data } else { unsafe { nil } }
		len:  data.len
	}
	c.content_type = ''
}

// bytes sets the body from a producer that writes into the response's reusable
// byte buffer, so a body built per request costs no intermediate string. The
// content type is `application/octet-stream` unless a `Content-Type` header is
// set.
//
//	c.resp.bytes(fn (mut out []u8) ! {
//		out << 'hello'.bytes()
//	})!
pub fn (mut c Response) bytes(produce BytesProducer) ! {
	c.body_buf.clear()
	c.body = Text{}
	produce(mut c.body_buf)!
	c.body = Bytes{}
	c.content_type = ''
}

// html_bytes is `html` for a body produced into the response's reusable byte
// buffer, so a large page is rendered without an intermediate string.
//
//	c.resp.html_bytes(fn (mut out []u8) ! {
//		render_page(mut out, page)
//	})!
pub fn (mut c Response) html_bytes(produce BytesProducer) ! {
	c.bytes(produce)!
	c.content_type = content_type_html
}

// text sets a plain-text body from a value with `str() string` and its content
// type; a string is stored as it is, any other value is converted with `str()`.
// The content type is the builder default; a `Content-Type` header written with
// `append_header` or `set_header` wins over it.
pub fn (mut c Response) text[T](s T) {
	c.set_text_body(s, content_type_text)
}

// html sets an HTML body from a value with `str() string` and its content type;
// a string is stored as it is, any other value is converted with `str()`. An
// explicit `Content-Type` header wins over it.
pub fn (mut c Response) html[T](s T) {
	c.set_text_body(s, content_type_html)
}

fn (mut c Response) set_text_body[T](s T, content_type string) {
	$if T is string {
		c.body = Text{
			value: s
		}
	} $else {
		c.body = Text{
			value: s.str()
		}
	}
	c.content_type = content_type
}

// no_content answers with a 204 and no body.
pub fn (mut c Response) no_content() {
	c.status = 204
	c.body = Text{}
	c.content_type = ''
}

// not_modified answers with a 304 and no body, keeping the headers already set
// (for example ETag and Cache-Control). The content type is cleared because a 304
// carries no representation body.
pub fn (mut c Response) not_modified() {
	c.status = 304
	c.body = Text{}
	c.content_type = ''
}

// close_connection asks the transport to close the connection after this
// response by writing `Connection: close` into the response headers. It is the
// response-side form of the transport's own `Connection: close` decision and is
// ignored by protocols that do not have that header.
pub fn (mut c Response) close_connection() {
	if !c.closes_connection() {
		c.headers << 'Connection: close\r\n'.bytes()
	}
}

// closes_connection reports whether the response carries a `Connection` header
// with the `close` token. Other tokens such as `keep-alive` do not close it.
pub fn (c &Response) closes_connection() bool {
	for value in header_values(c.headers, 'connection') {
		for part in value.split(',') {
			if strings.equal_fold(part.trim_space(), 'close') {
				return true
			}
		}
	}
	return false
}

// file sets a body the adapter sends from disk. The content type is guessed from
// the extension and set as the builder default, so a snapshot and an in-process
// test see the same type the adapter writes. A `Content-Type` header set through
// `c.resp` overrides it.
pub fn (mut c Response) file(path string) {
	c.body = File{
		path: path
	}
	c.content_type = mime_for(path)
}

// file_range sets a file body restricted to `range`, which selects a byte slice
// of the file. The content type is guessed from the extension and set as the
// builder default; a `Content-Type` header overrides it. An invalid range is
// rejected by the adapter with a 500, because the handler promised bytes the
// file does not have.
pub fn (mut c Response) file_range(path string, range FileRange) {
	c.body = File{
		path:  path
		range: range
	}
	c.content_type = mime_for(path)
}

// stream sets a body the adapter produces after the head is written. Each
// `write` reaches the client as it happens, so the producer decides the pace:
//
//	c.resp.stream(fn (mut w io.Writer) ! {
//		w.write('hello'.bytes())!
//	})
//
// The content type is `application/octet-stream` unless a `Content-Type` header
// is set.
pub fn (mut c Response) stream(produce StreamProducer) {
	c.body = Stream{
		produce: produce
	}
	c.content_type = ''
}

// snapshot returns the finished response as a value. It is what `App.serve`
// returns to a test; a handler never calls it. A `Bytes` body is copied into a
// `Text` string, because the snapshot outlives the reusable response buffer.
pub fn (c &Response) snapshot() Reply {
	body := match c.body {
		Bytes { Body(Text{ value: c.body_buf.bytestr() }) }
		BytesView { Body(Text{ value: c.body.bytes().bytestr() }) }
		else { c.body }
	}
	return Reply{c.status, c.content_type, body}
}

// CookieOpts configures one cookie. The defaults produce a session cookie for
// the whole host, not sent on cross-site requests and not readable from
// JavaScript (`SameSite=Lax`, `HttpOnly`): pass `secure: true` and a `max_age`
// for anything that carries a session, and `http_only: false` for a cookie your
// own JavaScript has to read.
@[params]
pub struct CookieOpts {
pub:
	path      string = '/'
	domain    string
	max_age   int
	secure    bool
	http_only bool     = true
	same_site SameSite = .lax
}

// header_value returns the attribute value as the header spells it, so code
// outside the module can build a `Set-Cookie` value of its own.
pub fn (s SameSite) header_value() string {
	return match s {
		.lax { 'Lax' }
		.strict { 'Strict' }
		.none { 'None' }
	}
}

// cookie_header renders one `Set-Cookie` value. An empty path and domain are
// omitted; `max_age: 0` means a session cookie, a negative value deletes it.
fn cookie_header(name string, value string, opts CookieOpts) string {
	mut sb := strings.new_builder(64)
	sb.write_string2(name, '=')
	sb.write_string(value)
	if opts.path != '' {
		sb.write_string2('; Path=', opts.path)
	}
	if opts.domain != '' {
		sb.write_string2('; Domain=', opts.domain)
	}
	if opts.max_age != 0 {
		sb.write_string2('; Max-Age=', opts.max_age.str())
	}
	sb.write_string2('; SameSite=', opts.same_site.header_value())
	if opts.secure {
		sb.write_string('; Secure')
	}
	if opts.http_only {
		sb.write_string('; HttpOnly')
	}
	return sb.str()
}

// redirect_with answers with `status` and a `Location` header, and no body. The
// caller chooses the status, so a middleware can preserve the method with a 307
// or 308 instead of using the 302 of `redirect`.
pub fn (mut c Response) redirect_with(status int, url string) ! {
	c.status = status
	c.body = Text{}
	c.content_type = ''
	c.append_header(.location, url)!
}

// redirect answers with a 302 and a `Location` header, and no body.
pub fn (mut c Response) redirect(url string) ! {
	c.redirect_with(302, url)!
}

// sse answers with a server-sent-events stream: `text/event-stream` and
// `Cache-Control: no-cache`. The producer runs inside the handler, so the
// connection holds one worker thread for the whole body: a long-lived stream is
// bounded by the worker pool.
//
// The producer writes the bytes itself, one whole event per `write`. A producer
// that writes events uses `sse_events` instead, so the framing is done for it:
//
//	c.resp.sse(fn (mut w io.Writer) ! {
//		w.write('data: one\n\n'.bytes())!
//	})!
pub fn (mut c Response) sse(produce StreamProducer) ! {
	c.sse_headers()!
	c.body = Stream{
		produce: produce
	}
}

// sse_events answers with a server-sent-events stream and hands the producer a
// framing writer, so every event is one `data:` block per line of its payload and
// a value cannot inject a field. `comment` is the keep-alive a proxy needs:
//
//	c.resp.sse_events(fn (mut s vix.SSESender) ! {
//		for i in 1 .. 4 {
//			s.send(vix.SSEEvent{event: 'tick', data: '${i}'})!
//		}
//		s.comment('done')!
//	})!
//
// The same worker-pool limit applies: the producer runs inside the handler.
pub fn (mut c Response) sse_events(produce SSEProducer) ! {
	c.sse_headers()!
	c.body = Stream{
		produce: fn [produce] (mut w io.Writer) ! {
			mut events := sse_sender(mut w)
			produce(mut events)!
		}
	}
}

// sse_headers writes the headers every event stream carries and clears the
// content type, which the header block now owns. `X-Accel-Buffering: no` is for
// a stream behind nginx, which buffers a response it considers small; every
// other proxy ignores an unknown header, so it is always written instead of
// being an option a deployment forgets.
fn (mut c Response) sse_headers() ! {
	c.set_header(.content_type, content_type_events)!
	c.append_header(.cache_control, 'no-cache')!
	c.append_header_custom('X-Accel-Buffering', 'no')!
	c.content_type = ''
}

// set_cookie appends a `Set-Cookie` header. Neither the name nor the value is
// escaped: the name must be an HTTP token and the value must be a cookie-octet
// string (no control bytes, space, `"`, `,`, `;` or `\`), otherwise the browser
// truncates what it cannot parse; an invalid name or value is an error.
// `same_site: .none` requires `secure: true`, otherwise the browser drops the
// cookie; a negative `max_age` deletes it.
pub fn (mut c Response) set_cookie(name string, value string, opts CookieOpts) ! {
	if !valid_cookie_name(name) {
		return error('vix: cookie name "${name}" is not an HTTP token')
	}
	if !valid_cookie_value(value) {
		return error('vix: cookie value for "${name}" contains a byte a cookie cannot carry')
	}
	if opts.same_site == .none && !opts.secure {
		return error('vix: a SameSite=None cookie must be Secure')
	}
	if !valid_cookie_attr(opts.path) {
		return error('vix: cookie path contains a byte a cookie cannot carry')
	}
	if !valid_cookie_attr(opts.domain) {
		return error('vix: cookie domain contains a byte a cookie cannot carry')
	}
	c.append_header(.set_cookie, cookie_header(name, value, opts))!
}

// valid_cookie_name reports whether `name` is an HTTP token, which is what a
// cookie name has to be.
fn valid_cookie_name(name string) bool {
	return ihttp.is_token(name)
}

// valid_cookie_value reports whether `value` is made of cookie-octet bytes: no
// control byte, space, quote, comma, semicolon or backslash.
fn valid_cookie_value(value string) bool {
	for b in value.bytes() {
		if b < 0x21 || b > 0x7e || b == `"` || b == `,` || b == `;` || b == `\\` {
			return false
		}
	}
	return true
}

// valid_cookie_attr reports whether a cookie attribute value is free of control
// bytes and the `;` that would end the attribute early.
fn valid_cookie_attr(value string) bool {
	for b in value.bytes() {
		if b < 0x20 || b == 0x7f || b == `;` {
			return false
		}
	}
	return true
}

// delete_cookie expires a cookie the browser holds under `name`, by sending it
// with an empty value and a negative `Max-Age`. The browser matches a deletion
// on name, domain and path, so pass the same `path`, `domain` and `secure`
// attributes the cookie was set with; the defaults are `path: '/'`, no domain
// and the other `CookieOpts` defaults. `max_age` is always `-1`, whatever the
// caller passes.
pub fn (mut c Response) delete_cookie(name string, opts CookieOpts) ! {
	c.set_cookie(name, '', CookieOpts{
		path:      opts.path
		domain:    opts.domain
		max_age:   -1
		secure:    opts.secure
		http_only: opts.http_only
		same_site: opts.same_site
	})!
}
