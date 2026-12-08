module vix

import json2
import strings

// Response is what a handler returns: a status, a body and the response
// headers. It is passed by value on purpose — a reference buys nothing —
// and a chainable method returns a modified copy, so an intermediate value is
// still usable.
pub struct Response {
pub mut:
	status  int = 200
	body    Body
	headers []HeaderKV
}

// Body is the response payload. The first variant is the zero value, so a
// Response without an explicit body carries an empty text body.
pub type Body = Text | File | Stream

// Text is a response body held in memory.
pub struct Text {
pub:
	value string
}

// File is a response body read from disk by the adapter. The content type is
// guessed from the extension; set a `Content-Type` header to override it.
pub struct File {
pub:
	path string
}

// Stream is a response body produced after the headers are written. The body
// carries no content type: set a `Content-Type` header before the stream
// starts, and the adapter writes `application/octet-stream` when none is set.
// The status is written with the headers, so a plug can still change it while it
// holds the response and a change after the stream starts is lost. The adapter
// supplies the writer and frames the body.
pub struct Stream {
pub:
	produce StreamProducer = unsafe { nil }
}

// StreamWriter is what a stream producer writes into. The adapter supplies the
// implementation, so the core knows nothing about the transport: `write` sends
// one chunk to the client immediately, which is what makes a server-sent event
// visible before the next one exists.
pub interface StreamWriter {
mut:
	write(chunk []u8) !
}

// StreamProducer writes the body of a `Stream` response after the head has been
// sent. Returning ends the body. Returning an error or panicking closes the
// connection without the end of the body, because a half-written body cannot be
// recovered; a producer must return as soon as `write` fails, which is how it
// learns that the client is gone.
pub type StreamProducer = fn (mut w StreamWriter) !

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

// single_header builds the one-element header list the builders use.
fn single_header(name HeaderName, value string) []HeaderKV {
	return [HeaderKV{
		key:   name.str()
		value: value
	}]
}

// json returns a 200 JSON response encoded with `json2`. The builder never
// fails: a value the encoder cannot represent is written as `null`. Every builder
// starts at 200, so another status is `.status(code)`:
//
//	vix.json(user).status(201)
pub fn json[T](v T) Response {
	return Response{
		body:    Text{
			value: json2.encode[T](v)
		}
		headers: single_header(.content_type, content_type_json)
	}
}

// text returns a plain-text response.
pub fn text(s string) Response {
	return Response{
		body:    Text{
			value: s
		}
		headers: single_header(.content_type, content_type_text)
	}
}

// html returns an HTML response.
pub fn html(s string) Response {
	return Response{
		body:    Text{
			value: s
		}
		headers: single_header(.content_type, content_type_html)
	}
}

// redirect returns a 302 response with a `Location` header and an empty body.
pub fn redirect(url string) Response {
	return Response{
		status:  302
		headers: single_header(.location, url)
	}
}

// no_content returns a 204 response with an empty body and no headers.
pub fn no_content() Response {
	return Response{
		status: 204
	}
}

// file returns a response that the adapter sends from disk. The content type is
// guessed from the extension; add a `Content-Type` header to override it.
pub fn file(path string) Response {
	return Response{
		body: File{
			path: path
		}
	}
}

// stream returns a response whose body the adapter produces after the head is
// written. Each `write` reaches the client as it happens, so the producer decides
// the pace of the response:
//
//	vix.stream(fn (mut w vix.StreamWriter) ! {
//		w.write('hello'.bytes())!
//	})
//
// The content type is `application/octet-stream` unless a `Content-Type` header
// is set.
pub fn stream(produce StreamProducer) Response {
	return Response{
		body: Stream{
			produce: produce
		}
	}
}

// sse returns a server-sent-events response: `text/event-stream` and
// `Cache-Control: no-cache`. The producer writes whole events, each one a
// `data:` line and a blank line:
//
//	vix.sse(fn (mut w vix.StreamWriter) ! {
//		w.write('data: hello\n\n'.bytes())!
//	})
pub fn sse(produce StreamProducer) Response {
	return stream(produce).header(.content_type, content_type_events).header(.cache_control, 'no-cache')
}

// header appends a response header by its known name and returns the modified
// copy. It is `header_custom` with the canonical spelling filled in.
pub fn (r Response) header(name HeaderName, value string) Response {
	return r.header_custom(name.str(), value)
}

// header_custom appends a response header for a name that has no `HeaderName`
// and returns the modified copy. Repeated keys are kept in order, which is what
// `Set-Cookie` needs. The result is a slice of exact length: with spare
// capacity it would share its backing array with the value it came from, and
// two chains from the same base would overwrite each other's last header.
pub fn (r Response) header_custom(key string, value string) Response {
	mut headers := []HeaderKV{cap: r.headers.len + 1}
	headers << r.headers
	headers << HeaderKV{
		key:   key
		value: value
	}
	mut out := r
	out.headers = headers
	return out
}

// status sets the status code and returns the modified copy.
pub fn (r Response) status(code int) Response {
	mut out := r
	out.status = code
	return out
}

// cookie appends a `Set-Cookie` header and returns the modified copy. Neither
// the name nor the value is escaped: the name must be an HTTP token and the
// value must not contain `;`, `,` or a space, otherwise the browser truncates
// what it cannot parse. `same_site: .none` requires `secure: true`, otherwise
// the browser drops the cookie; a negative `max_age` deletes it.
pub fn (r Response) cookie(name string, value string, opts CookieOpts) Response {
	return r.header(.set_cookie, cookie_header(name, value, opts))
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

// json returns a 200 JSON response; it is the method form of the builder, for
// handlers that read better as `ctx.json(v).status(201)`.
pub fn (_ &Ctx) json[T](v T) Response {
	return json[T](v)
}

// text returns a plain-text response; it is the method form of the builder.
pub fn (_ &Ctx) text(s string) Response {
	return text(s)
}

// html returns an HTML response; it is the method form of the builder.
pub fn (_ &Ctx) html(s string) Response {
	return html(s)
}

// redirect returns a 302 response; it is the method form of the builder.
pub fn (_ &Ctx) redirect(url string) Response {
	return redirect(url)
}
