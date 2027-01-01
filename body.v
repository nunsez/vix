module vix

import io
import json2

// Buffered is a request body the adapter already holds in memory: the whole body
// is in `data`, borrowed from the transport buffer and valid only for the
// request. It is the zero variant of `BodySource`, so a `RawRequest` that sets no
// body carries an empty one.
pub struct Buffered {
pub mut:
	data []u8
}

// Streaming is a request body the adapter delivers in chunks. `reader` is the
// body as the transport hands it over, and `length` is the declared
// `Content-Length`, or `-1` when the transport does not know it (a chunked
// request). The length is a hint for the early size check and for sizing the
// buffer `body_str` fills; the reader is what decides how much actually arrives.
//
// The reader must signal the end of the body with `io.Eof`; a read of zero bytes
// with no error ends the body too, which is the same rule `io.read_all` follows,
// so a transport that stops early cannot make the body look longer than it is.
pub struct Streaming {
pub mut:
	reader io.Reader
	length i64
}

// BodySource is where the request body comes from: the adapter's buffer when the
// whole body is already in memory, or a stream when the transport delivers it in
// chunks. Exactly one variant is set, so a body has one representation and no
// reader ever competes with a buffer.
//
// A handler never touches it. `body_bytes`, `body_str` and `body_reader` are the
// only readers, and all work the same on either variant: a buffered body is served
// from memory and a streamed one is read through the transport.
pub type BodySource = Buffered | Streaming

// body_length returns how many bytes the body holds or announces: the buffer
// length for a buffered body, the declared length for a stream, or `-1` when the
// stream's length is unknown. An adapter calls it before it reads anything, so a
// declared body over the limit is refused without being buffered.
pub fn (r &RawRequest) body_length() i64 {
	match r.source {
		Buffered {
			return i64(r.source.data.len)
		}
		Streaming {
			return r.source.length
		}
	}
}

// body_drained reports whether the transport still holds bytes of this body. A
// buffered body is already in the adapter's hands, so it is always drained; a
// streamed one is drained once a read reached its end.
//
// It is the adapter's question, not the handler's. A handler that reads part of a
// stream and returns leaves the rest on the wire, so an adapter that reuses the
// connection must read it first; `body_taken` cannot answer this, because it is
// true from the moment the body is handed out.
pub fn (r &RawRequest) body_drained() bool {
	match r.source {
		Buffered {
			return true
		}
		Streaming {
			return r.body_complete
		}
	}
}

// discard_body reads and drops whatever the handler left of the body, so an
// adapter that reuses the connection can do so. A buffered body needs nothing; a
// streamed one is read to its end under `limits`, the same bound the handler saw,
// and the bytes the handler already read count against it. An error means the
// rest cannot be read safely — the body is over the limit or the transport failed
// — and the connection must be closed instead of reused.
//
// The adapter calls it after the request ended, never a handler: `RawRequest` is
// the transport's half of the request.
pub fn (mut r RawRequest) discard_body(limits Limits) ! {
	match r.source {
		Buffered {
			// The whole body is already in memory; nothing is left on the wire.
			return
		}
		Streaming {
			if r.body_complete {
				return
			}
			// The limiter marks the body drained when it reaches the end, so the
			// loop only has to read until the reader says it is over.
			mut reader := io.Reader(&LimitReader{
				stream: r.source.reader
				limits: limits.resolved()
				raw:    r
			})
			mut buf := []u8{len: body_chunk}
			for {
				n := reader.read(mut buf) or {
					if err is io.Eof {
						return
					}
					return err
				}
				if n == 0 {
					return
				}
			}
		}
	}
}

// BodyReader is a concrete request body reader. A buffered body is read from a
// view of the adapter's slice without an interface box or a heap allocation; a
// streamed body is read through the transport reader under the application's
// body limit. It is valid only for the request and must not be retained.
pub struct BodyReader {
mut:
	data       []u8
	pos        int
	stream     io.Reader
	limits     Limits
	raw        &RawRequest
	has_stream bool
}

// read implements the same contract as `io.Reader`: the end of the body is
// reported as `io.Eof`, a zero-byte read with no error also ends it, and a
// streamed read counts against the request's single body budget.
pub fn (mut r BodyReader) read(mut buf []u8) !int {
	if r.has_stream {
		mut stream := r.stream
		n := stream.read(mut buf) or {
			if err is io.Eof {
				r.raw.body_complete = true
			}
			return err
		}
		r.raw.body_read += n
		if r.raw.body_read > r.limits.max_body_size {
			return error_body_too_large(r.raw.body_read, r.limits.max_body_size)
		}
		if n == 0 {
			r.raw.body_complete = true
		}
		return n
	}
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	n := copy(mut buf, r.data[r.pos..])
	r.pos += n
	return n
}

// body_reader returns the request body as a stream. It is the only way to read a
// body that must not be held in memory: a buffered body is served from the
// adapter's slice, a streamed one straight from the transport.
//
// The body is read once. A second call, or a `body_str` call after the body was
// handed out, is an error instead of a silent empty read. The reader enforces the
// application's `max_body_size` while it reads, so a streamed body that announces
// no length cannot exceed the limit either.
//
// A handler that reads the body through this reader must not retain it past the
// request: the transport owns the bytes.
//
// For a body a handler needs whole, `body_bytes` is the cheaper accessor: it
// returns the buffered view without copying, or fills one reusable request buffer
// for a streamed body.
pub fn (mut c Request) body_reader() !BodyReader {
	c.check_alive('body_reader')
	if isnil(c.raw) {
		return BodyReader{
			stream: io.Reader(unsafe { nil })
			raw:    unsafe { nil }
		}
	}
	if c.raw.body_taken {
		return body_consumed_error()
	}
	match c.raw.source {
		Buffered {
			// A buffered body has a length, so one check decides it and the reader
			// needs no limiter of its own. The mark is set after the check, so a
			// refused body is still readable: a handler that catches the `413` gets
			// the same `413` again, not a `500 body_consumed`.
			if err := c.body_limit_error(i64(c.raw.source.data.len)) {
				return err
			}
			c.raw.body_taken = true
			return BodyReader{
				data:   c.raw.source.data
				stream: io.Reader(unsafe { nil })
				raw:    c.raw
			}
		}
		Streaming {
			c.raw.body_taken = true
			return BodyReader{
				stream:     c.raw.source.reader
				limits:     c.resolved_limits()
				raw:        c.raw
				has_stream: true
			}
		}
	}
}

// body_bytes returns the whole request body as bytes without copying a buffered
// body. The slice is borrowed for the request only: a handler must not retain it
// after returning, and the transport reuses the read buffer for the next request.
// A streamed body is read under the application's `max_body_size` into one
// request-owned buffer, which `clear_after_response` drops after the response.
//
// The body is consumed like every other accessor: a second `body_bytes`,
// `body_str`, `body_reader` or `multipart` call is a `500 body_consumed`.
pub fn (mut c Request) body_bytes() ![]u8 {
	c.check_alive('body_bytes')
	if isnil(c.raw) {
		return []u8{}
	}
	if c.raw.body_taken {
		return body_consumed_error()
	}
	match c.raw.source {
		Buffered {
			if err := c.body_limit_error(i64(c.raw.source.data.len)) {
				return err
			}
			c.raw.body_taken = true
			return c.raw.source.data
		}
		Streaming {
			c.raw.body_taken = true
			mut reader := BodyReader{
				stream:     c.raw.source.reader
				limits:     c.resolved_limits()
				raw:        c.raw
				has_stream: true
			}
			c.cached_body = read_body_str(mut reader, c.raw.source.length)!
			if c.cached_body.len == 0 {
				return []u8{}
			}
			return unsafe { (&u8(c.cached_body.str)).vbytes(c.cached_body.len) }
		}
	}
}

// body_str returns the request body as text, read once per request and cached.
// It is the accessor for a body a handler needs whole — a JSON payload, a form —
// and it is bounded by the application's `max_body_size`: a buffered body is
// checked before it is copied, a streamed one is read under the same limit and a
// body over it is the same `413` the dispatcher would have answered. For a body
// that only needs bytes, `body_bytes` returns a buffered view without the copy.
//
// It shares the one body source with `body_bytes` and `body_reader`, so a handler uses one or the
// other, never both.
pub fn (mut c Request) body_str() !string {
	c.check_alive('body_str')
	if c.body_ready {
		return c.cached_body
	}
	if isnil(c.raw) {
		return ''
	}
	if c.raw.body_taken {
		return body_consumed_error()
	}
	match c.raw.source {
		Buffered {
			if err := c.body_limit_error(i64(c.raw.source.data.len)) {
				return err
			}
			c.raw.body_taken = true
			c.cached_body = c.raw.source.data.bytestr()
		}
		Streaming {
			mut reader := c.body_reader()!
			c.cached_body = read_body_str(mut reader, c.raw.source.length)!
		}
	}
	c.body_ready = true
	return c.cached_body
}

// body_i64 parses the request body strictly as a 64-bit signed integer.
// Surrounding ASCII whitespace is ignored; a missing, empty, malformed or
// overflowing body is a `400 invalid_body`. It consumes the body like body_str;
// a buffered body is parsed in place and a streamed one is scanned through a
// stack word, so neither path copies the body.
@[direct_array_access]
pub fn (mut c Request) body_i64() !i64 {
	c.check_alive('body_i64')
	if isnil(c.raw) {
		return body_i64_error('the request body is empty')
	}
	if c.raw.body_taken {
		return body_consumed_error()
	}
	match c.raw.source {
		Buffered {
			if err := c.body_limit_error(i64(c.raw.source.data.len)) {
				return err
			}
			c.raw.body_taken = true
			data := c.raw.source.data
			mut start := 0
			mut end := data.len
			for start < end && body_ascii_space(data[start]) {
				start++
			}
			for end > start && body_ascii_space(data[end - 1]) {
				end--
			}
			if start == end {
				return body_i64_error('the request body is empty')
			}
			ptr := unsafe { &data[start] }
			return parse_int_bytes(ptr, end - start, 64, false, false) or {
				return body_i64_error('the request body is not an integer')
			}
		}
		Streaming {
			c.raw.body_taken = true
			mut lim := LimitReader{
				stream: c.raw.source.reader
				limits: c.resolved_limits()
				raw:    c.raw
			}
			cutoff := u64(1) << 63
			mut limit := cutoff - 1
			mut neg := false
			mut started := false
			mut digits := 0
			mut mag := u64(0)
			mut state := 0 // 0 leading space, 1 token, 2 trailing space
			mut invalid := false
			mut overflow := false
			for {
				mut word := u64(0)
				mut buf := unsafe { (&u8(&word)).vbytes(8) }
				n := lim.read(mut buf) or {
					if err is io.Eof {
						break
					}
					return err
				}
				if n == 0 {
					break
				}
				bytes := unsafe { (&u8(&word)).vbytes(n) }
				for i in 0 .. n {
					b := bytes[i]
					if state == 0 {
						if body_ascii_space(b) {
							continue
						}
						state = 1
					}
					if state == 1 {
						if body_ascii_space(b) {
							state = 2
							continue
						}
						if !started {
							started = true
							if b == `+` {
								continue
							}
							if b == `-` {
								neg = true
								limit = cutoff
								continue
							}
						}
						if b < `0` || b > `9` {
							invalid = true
							continue
						}
						d := u64(b - `0`)
						if mag > limit / 10 || (mag == limit / 10 && d > limit % 10) {
							overflow = true
							continue
						}
						mag = mag * 10 + d
						digits++
						continue
					}
					if !body_ascii_space(b) {
						invalid = true
					}
				}
			}
			if invalid || overflow {
				return body_i64_error('the request body is not an integer')
			}
			if !started {
				return body_i64_error('the request body is empty')
			}
			if digits == 0 {
				return body_i64_error('the request body is not an integer')
			}
			if neg {
				if mag == cutoff {
					return -i64(mag - 1) - 1
				}
				return -i64(mag)
			}
			return i64(mag)
		}
	}
}

// body_ascii_space reports whether b is an ASCII whitespace byte, matching the
// edges trim_space() removes from a body.
fn body_ascii_space(b u8) bool {
	return b == ` ` || (b >= 9 && b <= 13)
}

// body_i64_error is the `400` a body that is not a strict 64-bit integer is
// answered with.
fn body_i64_error(message string) IError {
	return fail(status: 400, code: 'invalid_body', message: message)
}

// json decodes the request body as JSON into `T`. It is the accessor a JSON API
// handler uses instead of `json2.decode[T](c.req.body_str()!)`: a buffered body
// is decoded from a view of the adapter's slice, so its bytes are not copied
// first, and a streamed one is read through the body reader, which already
// enforces `max_body_size`.
//
// The body is consumed like every other accessor: a second `json`, `body_str`,
// `body_reader` or `multipart` call is a `500 body_consumed`, whatever the
// source. A body that is not JSON is a `400 invalid_json` of the framework's
// own, with the decoder's message kept for the dev-mode problem body; passing
// the decoder's error through would answer a client's mistake with a `500`.
pub fn (mut c Request) json[T]() !T {
	c.check_alive('json')
	if isnil(c.raw) {
		return json_error('the request has no body')
	}
	if c.raw.body_taken {
		return body_consumed_error()
	}
	match c.raw.source {
		Buffered {
			if err := c.body_limit_error(i64(c.raw.source.data.len)) {
				return err
			}
			c.raw.body_taken = true
			if c.raw.source.data.len == 0 {
				// `tos` panics on a nil pointer, and an empty slice has one, so the
				// empty body is answered before the view is built.
				return json_error('the request body is empty')
			}
			// The decoder reads the adapter's bytes in place; the view does not
			// outlive the call and nothing retains it.
			view := unsafe { tos(c.raw.source.data.data, c.raw.source.data.len) }
			value := json2.decode[T](view) or { return json_error(err.msg()) }
			return value
		}
		Streaming {
			mut reader := c.body_reader()!
			body := read_body_str(mut reader, c.raw.source.length)!
			value := json2.decode[T](body) or { return json_error(err.msg()) }
			return value
		}
	}
}

// json_error is the `400` a body that is not JSON is answered with.
fn json_error(message string) IError {
	return fail(status: 400, code: 'invalid_json', message: message)
}

// body_consumed_error is the failure of a second read of a body that was already
// handed out. It is a handler bug, not a client error: the body is one stream and
// the framework does not buffer it twice behind the handler's back.
fn body_consumed_error() IError {
	return fail(
		status:  500
		code:    'body_consumed'
		message: 'the request body was already read; body_bytes(), body_reader() and body_str() may be called once'
	)
}

// resolved_limits is the application's resolved limits, or the defaults when the
// request has no application behind it, as in a unit test that builds a `Ctx` by
// hand.
fn (c &Request) resolved_limits() Limits {
	if isnil(c.app_ptr) {
		return Limits{}.resolved()
	}
	return c.app_ptr.limits
}

// body_limit_error is the `413` a body of `length` bytes violates, or none.
fn (c &Request) body_limit_error(length i64) ?HttpError {
	if isnil(c.app_ptr) {
		return Limits{}.check_body_size(length)
	}
	return c.app_ptr.limits.body_error(length)
}

// read_body_str reads a body source into a string. `hint` is the declared length:
// the buffer is reserved for it up to `body_reserve`, so a body that arrives as
// announced is read without a single reallocation. A body longer than announced,
// or one with no length at all, still reads to its end, which the limit check
// caps.
//
// The reservation is bounded on purpose. `hint` is a number the client chose, so
// trusting it would let a request with a large `Content-Length` and an empty body
// allocate that much before a byte arrives.
//
// The reader fills the buffer the string points at and nothing writes to it
// afterwards, so a streamed body is copied once, like a buffered one, and not
// through a chunk buffer and a second copy of the output.
fn read_body_str(mut reader BodyReader, hint i64) !string {
	mut out := []u8{len: 0, cap: body_reserve_for(hint)}
	// `out.len` is the space the buffer has and `filled` is how much of it is real,
	// the same split `io.read_all` uses. The last byte is never offered to the
	// reader: it is kept for the terminator a V string needs, so a body that fills
	// its buffer does not force a reallocation for that one byte.
	unsafe {
		out.grow_len(out.cap)
	}
	mut filled := 0
	for {
		if filled == out.len - 1 {
			// The buffer is full and the body may be over. One byte decides which:
			// growing first would copy the whole body only to find the end, which is
			// what an announced length would have told us for free.
			mut probe := []u8{len: 1}
			n := reader.read(mut probe) or {
				if err is io.Eof {
					break
				}
				return err
			}
			if n == 0 {
				break
			}
			unsafe {
				out.grow_len(out.len)
				out[filled] = probe[0]
			}
			filled++
			continue
		}
		n := reader.read(mut out[filled..out.len - 1]) or {
			if err is io.Eof {
				break
			}
			return err
		}
		filled += n
		if n == 0 {
			break
		}
	}
	if filled == 0 {
		return ''
	}
	// `tos` takes a C string, so the body needs a terminator after it: `url.v`
	// writes the same byte before it hands a buffer to `tos`, and a V string that
	// a C function reads has to end in zero.
	unsafe {
		out[filled] = 0
		return tos(out.data, filled)
	}
}

// body_chunk is how much a streamed body is read at a time: small enough to stay
// in cache, large enough that a big body costs few reads.
const body_chunk = 8 * 1024

// body_reserve is the most a declared length may pre-allocate. A larger body is
// still read whole; it just grows the buffer instead of reserving it up front.
const body_reserve = 64 * 1024

// body_reserve_for is the buffer a streamed body is read into: the announced
// length, bounded, plus the byte the terminator needs. A length the transport does
// not know (`-1`) starts at one chunk; a declared zero starts at the terminator,
// so an empty body allocates one byte and not eight kilobytes.
fn body_reserve_for(hint i64) int {
	if hint < 0 {
		return body_chunk + 1
	}
	if hint > body_reserve {
		return body_reserve + 1
	}
	return int(hint) + 1
}

// SliceReader is an `io.Reader` over a body the adapter already buffered. It
// copies, so the caller never holds a slice the transport may reuse.
struct SliceReader {
mut:
	data []u8
	pos  int
}

fn (mut r SliceReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	n := copy(mut buf, r.data[r.pos..])
	r.pos += n
	return n
}

// LimitReader caps a streamed body at the application limit. It is the one place
// the limit is enforced while reading, because the dispatcher's check runs before
// a byte arrives and a stream may announce no length at all. It is also the one
// place that knows the body reached its end, so it marks the request drained
// there.
struct LimitReader {
mut:
	stream io.Reader
	limits Limits      // resolved, so the check reads no defaults
	raw    &RawRequest // the request the read count and the drain mark belong to
}

fn (mut l LimitReader) read(mut buf []u8) !int {
	mut stream := l.stream
	n := stream.read(mut buf) or {
		if err is io.Eof {
			l.raw.body_complete = true
		}
		return err
	}
	l.raw.body_read += n
	if l.raw.body_read > l.limits.max_body_size {
		return error_body_too_large(l.raw.body_read, l.limits.max_body_size)
	}
	if n == 0 {
		// A zero-byte read with no error is the end of the body, the same rule
		// `io.read_all` follows.
		l.raw.body_complete = true
	}
	return n
}
