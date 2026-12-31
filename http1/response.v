module http1

import hub
import io
import net
import os
import time
import vix
import vix.adapter.kit
import vix.internal.bytes as vbytes
import vix.internal.http as ihttp
import vix.socket_server

// stream_terminator ends a chunked body, and its absence is how a client learns
// that a producer failed after the head was already on the wire.
const stream_terminator = '0\r\n\r\n'

// scatter_min_body is the smallest body written with scatter-gather instead of
// copied into the connection's output buffer. A socketpair measurement puts the
// copy+send/sendmsg crossover near 2 KiB on Linux and 8 KiB on macOS, so 4 KiB
// keeps the small-response path on one buffer while large bodies avoid the copy.
const scatter_min_body = 4096

// write_error appends the answer a refused request gets: the status and message
// of `err` and a close, because the framing of the connection is no longer known.
// It appends rather than clears so an answer already queued on a pipelined
// connection is not lost when the next request is refused.
fn write_error(mut out []u8, err vix.HttpError, date string) {
	kit.write_head(mut out, kit.Head{
		status: err.status
		date:   date
		length: i64(err.message.len)
		close:  true
	})
	out << err.message.bytes()
}

// append_response_body copies a split response body into the connection's owned
// output buffer. It is the fallback when a scatter-gather or TLS write did not
// take the whole response, so the borrowed view never survives the request.
fn append_response_body(mut out []u8, body kit.ResponseBody) {
	if !body.with_body || body.len <= 0 {
		return
	}
	out.ensure_cap(out.len + body.len)
	at := unsafe { kit.put_raw(out, out.len, body.ptr, body.len) }
	unsafe {
		out.len = at
	}
}

// write_in_memory_response serializes an in-memory response. When no earlier
// output is queued, the head and body go out with one scatter-gather call (or
// through the TLS session directly) and the body is copied into the output buffer
// only when the write is partial or would block. The borrowed body is therefore
// always consumed before the request returns.
fn (mut s Conn) write_in_memory_response(mut c socket_server.Connection, date string) {
	c.acquire_out()
	if c.out.len == 0 && c.sent == 0 {
		body := kit.write_response_head_dated(mut c.out, &s.ctx, s.st.raw.method, date)
		if !body.with_body || body.len <= 0 {
			return
		}
		if body.len < scatter_min_body {
			append_response_body(mut c.out, body)
			return
		}
		if c.is_tls() && c.tls_record_fits(c.out.len, body.len) {
			// A head and body that fit in one TLS record are cheaper to copy into
			// the output buffer than to seal as two records.
			append_response_body(mut c.out, body)
			return
		}
		if !c.is_tls() {
			total := c.out.len + body.len
			sent := c.send_parts_raw(c.out.data, c.out.len, body.ptr, body.len)
			if sent > 0 && sent >= total {
				c.out.clear()
				c.sent = 0
				return
			}
			append_response_body(mut c.out, body)
			c.sent = if sent > 0 { sent } else { 0 }
			return
		}
		if !c.tls_handshaking() {
			head_len := c.out.len
			sent_head, mut ok := c.tls_write_raw(c.out.data, head_len)
			mut sent_body := 0
			if ok {
				sent_body, ok = c.tls_write_raw(unsafe { &u8(body.ptr) }, body.len)
			}
			if ok && sent_head == head_len && sent_body == body.len {
				c.out.clear()
				c.sent = 0
				return
			}
			append_response_body(mut c.out, body)
			c.sent = sent_head + sent_body
			return
		}
		append_response_body(mut c.out, body)
		return
	}
	kit.write_response_dated(mut c.out, &s.ctx, s.st.raw.method, date)
}

// refuse answers a request that does not fit in the buffer with the status its
// stage names, and ends the connection.
fn (mut s Conn) refuse(mut c socket_server.Connection, mut h hub.Hub) {
	err := if s.head_done {
		vix.fail(
			status:  413
			code:    'payload_too_large'
			message: 'the request body is larger than this transport reads'
		)
	} else {
		vix.fail(
			status:  431
			code:    'headers_too_large'
			message: 'the request head is larger than this transport reads'
		)
	}
	s.error(mut c, mut h, err)
}

// fail answers a request the parser refused with the status its reason names.
fn (mut s Conn) fail(mut c socket_server.Connection, mut h hub.Hub, code int) {
	s.error(mut c, mut h, head_failure(code, c.limits()))
}

// error writes a transport answer and ends the connection after it. When the
// socket cannot take the answer at once, the closing flag leaves it in the
// output buffer and `on_write` flushes it before finishing the connection.
fn (mut s Conn) error(mut c socket_server.Connection, mut h hub.Hub, err vix.HttpError) {
	c.acquire_out()
	write_error(mut c.out, err, s.worker.date.cached())
	c.closing = true
	if c.flush(mut h) {
		c.finish(mut h)
	}
}

// StreamWriter frames each chunk a producer writes and pushes it to the socket at
// once, because a stream is only useful if the client sees the bytes before the
// body ends.
struct StreamWriter {
mut:
	transport &socket_server.Connection = unsafe { nil }
	timeout   time.Duration
	buf       []u8
}

// write sends one chunk and reports it as written. A zero-length chunk would end
// the body, so it is not written at all.
fn (mut w StreamWriter) write(chunk []u8) !int {
	if chunk.len == 0 {
		return 0
	}
	w.buf.clear()
	vbytes.append_hex_lower(mut w.buf, chunk.len)
	w.buf << `\r`
	w.buf << `\n`
	unsafe { w.buf.push_many(chunk.data, chunk.len) }
	w.buf << `\r`
	w.buf << `\n`
	if !w.transport.write_all_blocking(w.buf, w.timeout) {
		return error('http1: the client is gone')
	}
	return chunk.len
}

// produce_guarded runs a stream producer under a recover frame and reports whether
// it returned instead of panicking. A panic after the head is on the wire cannot
// become an error response, so the missing terminator is the only signal the client
// gets.
fn produce_guarded(mut writer StreamWriter, produce vix.StreamProducer) bool {
	mut completed := false
	stream_frame(mut writer, produce, &completed)
	return completed
}

fn stream_frame(mut writer StreamWriter, produce vix.StreamProducer, completed &bool) {
	defer {
		if msg := recover() {
			eprintln('vix/http1: panic in a stream producer: ${msg}')
		}
	}
	mut out := io.Writer(&writer)
	produce(mut out) or {
		eprintln('vix/http1: stream producer failed: ${err.msg()}')
		return
	}
	unsafe {
		*completed = true
	}
}

// stream answers a `Stream` body. The head and every chunk go straight to the
// socket, because the client is waiting for bytes and not for the end of the body.
// The producer writes from this thread, so the descriptor goes back to blocking for
// the duration: the loop cannot turn while the body is being produced, and a stream
// is a takeover of the connection in everything but name.
fn (mut s Conn) stream(mut c socket_server.Connection, mut h hub.Hub) {
	produce := match s.ctx.resp.body {
		vix.Stream { s.ctx.resp.body.produce }
		else { vix.StreamProducer(unsafe { nil }) }
	}
	if isnil(produce) {
		s.error(mut c, mut h, vix.fail(
			status:  500
			code:    'no_stream'
			message: 'a stream response carries no producer'
		))
		return
	}
	with_body := !kit.bodyless(s.ctx.resp.status) && !kit.is_head(s.st.raw.method)
	head := kit.Head{
		status:       s.ctx.resp.status
		headers:      s.ctx.resp.headers
		content_type: kit.resolve_content_type(s.ctx.resp.headers, s.ctx.resp.content_type_or(s.ctx.resp.content_type),
			'application/octet-stream')
		date:         s.worker.date.cached()
		chunked:      with_body
		close:        with_body
	}
	mut head_bytes := []u8{cap: 512}
	kit.write_head(mut head_bytes, head)
	c.acquire_out()
	if !with_body {
		// A HEAD and a bodyless status end at the empty line, so the connection
		// stays with the loop and no producer runs.
		c.out << head_bytes
		if c.flush(mut h) && c.closing {
			c.finish(mut h)
		}
		return
	}
	if c.is_tls() {
		// A TLS stream cannot go back to a blocking descriptor: the session is
		// driven through the same non-blocking writes, polling between them.
		timeout := net.tcp_default_write_timeout
		if !c.write_all_blocking(c.out[c.sent..], timeout)
			|| !c.write_all_blocking(head_bytes, timeout) {
			c.take(mut h, true)
			return
		}
		mut tls_writer := StreamWriter{
			transport: &c
			timeout:   timeout
			buf:       []u8{cap: 1024}
		}
		if produce_guarded(mut tls_writer, produce) {
			c.write_all_blocking(stream_terminator.bytes(), timeout)
		}
		c.take(mut h, true)
		return
	}
	c.set_blocking(true)
	// Whatever an earlier pipelined response left unsent goes first, so the stream
	// does not overtake it.
	if !c.write_all_blocking(c.out[c.sent..], 0) || !c.write_all_blocking(head_bytes, 0) {
		c.take(mut h, true)
		return
	}
	mut writer := StreamWriter{
		transport: &c
		buf:       []u8{cap: 1024}
	}
	if produce_guarded(mut writer, produce) {
		c.write_all_blocking(stream_terminator.bytes(), 0)
	}
	c.take(mut h, true)
}

// file answers a `File` body. A plain `200` that carries a satisfiable single
// `Range` is answered as a `206` with the requested bytes; an unsatisfiable range
// is a `416`; a malformed or multi-range header is ignored and the whole file is
// served. Nothing is buffered: the head goes out first and the bytes follow from
// the file, so a large asset costs a fixed buffer and not its own size.
//
// It reports whether the connection is still usable. A file the handler promised
// but the transport cannot read is a `500` and ends the connection, because the
// response the handler built cannot be delivered.
fn (mut s Conn) file(mut c socket_server.Connection, mut h hub.Hub) bool {
	path := match s.ctx.resp.body {
		vix.File { s.ctx.resp.body.path }
		else { '' }
	}
	info := os.stat(path) or {
		eprintln('vix/http1: cannot serve "${path}": ${err.msg()}')
		s.error(mut c, mut h, vix.fail(
			status:  500
			code:    'file_unreadable'
			message: 'the file cannot be read'
		))
		return false
	}
	size := info.size
	resolved := kit.resolve_content_type(s.ctx.resp.headers, s.ctx.resp.content_type_or(s.ctx.resp.content_type),
		vix.mime_for(path))
	mut start := i64(0)
	mut length := size
	mut head := kit.Head{
		status:       s.ctx.resp.status
		headers:      s.ctx.resp.headers
		content_type: resolved
		extra:        '${vix.HeaderName.accept_ranges.str()}: bytes\r\n'
		date:         s.worker.date.cached()
		length:       size
	}
	// A range applies to a plain 200 only: a status the handler chose, and a 204 or
	// a 304, keep their own framing.
	if s.ctx.resp.status == 200 && !kit.bodyless(s.ctx.resp.status)
		&& if_range_holds(&s.ctx, &s.st.raw) {
		rng := ihttp.parse_range(vix.request_header(s.st.raw.headers, vix.HeaderName.range.str()), size)
		match rng.kind {
			.partial {
				start = rng.start
				length = rng.length
				head = kit.Head{
					status:       206
					headers:      s.ctx.resp.headers
					content_type: resolved
					extra:        '${vix.HeaderName.content_range.str()}: bytes ${rng.start}-${rng.start + rng.length - 1}/${size}\r\n'
					length:       rng.length
				}
			}
			.unsatisfiable {
				length = 0
				head = kit.Head{
					status:  416
					headers: s.ctx.resp.headers
					extra:   '${vix.HeaderName.content_range.str()}: bytes */${size}\r\n'
				}
			}
			.none {}
		}
	}
	mut head_bytes := []u8{cap: 512}
	kit.write_head(mut head_bytes, head)
	c.acquire_out()
	// A HEAD and a bodyless status end at the empty line, so the connection stays
	// with the loop and not one byte of the file is read.
	if kit.bodyless(s.ctx.resp.status) || kit.is_head(s.st.raw.method) || length == 0 {
		c.out << head_bytes
		return true
	}
	if c.is_tls() {
		timeout := net.tcp_default_write_timeout
		if !c.write_all_blocking(c.out[c.sent..], timeout)
			|| !c.write_all_blocking(head_bytes, timeout) {
			c.take(mut h, true)
			return false
		}
		c.out.clear()
		c.sent = 0
		if !c.send_file(path, start, length, timeout) {
			c.take(mut h, true)
			return false
		}
		return true
	}
	// The body is written from this thread, so the descriptor goes back to blocking
	// while it is sent: the loop cannot turn until the file is out, and the
	// alternative — queueing the file in the loop — would hold it in memory.
	c.set_blocking(true)
	mut ok := c.write_all_blocking(c.out[c.sent..], 0) && c.write_all_blocking(head_bytes, 0)
	c.out.clear()
	c.sent = 0
	if ok {
		ok = c.send_file(path, start, length, 0)
	}
	c.set_blocking(false)
	if !ok {
		c.take(mut h, true)
		return false
	}
	return true
}

// if_range_holds reports whether a request's `Range` may be honoured. An `If-Range`
// header makes the range conditional on the validator the client holds: when it
// does not name the current representation, the whole file is sent instead. A date
// is compared with the `Last-Modified` the handler wrote and an entity tag with its
// `ETag`, both as the handler spelled them, which is the comparison a client made
// when it stored the validator. An entity tag is compared strongly, so a weak tag
// never holds and the client gets the whole representation rather than a slice of a
// file it cannot prove it already has.
fn if_range_holds(c &vix.Ctx, raw &vix.RawRequest) bool {
	guard := vix.request_header(raw.headers, vix.HeaderName.if_range.str())
	if guard == '' {
		return true
	}
	etag := vix.header_value(c.resp.headers, vix.HeaderName.etag.str())
	modified := vix.header_value(c.resp.headers, vix.HeaderName.last_modified.str())
	return ihttp.if_range_holds(guard, etag, modified)
}
