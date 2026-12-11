module fast

import fasthttp
import io
import net
import os
import strconv
import strings
import time
import vix

const content_type_binary = 'application/octet-stream'
const chunked_header = '${vix.HeaderName.transfer_encoding.str()}: chunked\r\n'
const close_header = '${vix.HeaderName.connection.str()}: close\r\n'
const content_length_prefix = '${vix.HeaderName.content_length.str()}: '
const content_type_prefix = '${vix.HeaderName.content_type.str()}: '
const stream_terminator = '0\r\n\r\n'

// stream_write_timeout bounds one write of a stream. The connection descriptor
// stays non-blocking, so a client that stops reading cannot hold a worker
// forever: the timeout turns it into an error the producer sees.
const stream_write_timeout = 30 * time.second

// Head is the part of a response the adapter serializes before any body: the
// status, the headers the adapter keeps and the framing. `chunked` replaces
// `Content-Length` with `Transfer-Encoding: chunked`, which is what a stream
// needs; a bodyless status carries neither, and `close` tells the client the
// connection ends after the body.
struct Head {
	status       int
	headers      []u8
	content_type string
	extra        string
	length       i64
	chunked      bool
	close        bool
}

// write_response serializes a response whose body is in memory. The whole
// response is sized first and written in one pass: a single capacity check, then
// one copy per part. No intermediate string is built, so a response allocates
// only when the connection's buffer has to grow.
//
// A `File` and a `Stream` have their own writers, because neither body is in
// memory; a `Reply` whose body is one of them reaches this function only as a
// replacement it built itself.
fn write_response(mut out []u8, c &vix.Ctx, method []u8) {
	body := match c.resp.body {
		vix.Text { c.resp.body.value }
		else { '' }
	}
	head := Head{
		status:       c.resp.status
		headers:      c.resp.headers
		content_type: c.resp.content_type_or(c.resp.content_type)
		length:       i64(body.len)
	}
	// A 204 and a 304 are terminated by the header section and must not carry a
	// body. The check is on the final status, so a replacement response keeps its
	// own framing.
	with_body := !bodyless(c.resp.status) && !is_head(method)
	// One pass: the header block is already a byte slice, so the only unknown is
	// the fixed part of the head — the status line, the framing and the closing
	// line — which is bounded by 128 bytes. Reserving it up front removes the
	// sizing pass without an unchecked write.
	out.ensure_cap(out.len + head.headers.len + head.content_type.len + head.extra.len + 128 +
		if with_body { body.len } else { 0 })
	mut at := unsafe { put_head(out, out.len, head) }
	if with_body {
		at = unsafe { put_bytes(out, at, body) }
	}
	unsafe {
		out.len = at
	}
}

// write_head serializes a head without a body into `out`.
fn write_head(mut out []u8, head Head) {
	out.ensure_cap(out.len + head_size(head))
	at := unsafe { put_head(out, out.len, head) }
	unsafe {
		out.len = at
	}
}

// write_file answers a `File` body. A plain `200` that carries a satisfiable
// single `Range` is answered as a `206` with the requested bytes; an
// unsatisfiable range is a `416`; a malformed or multi-range header is ignored
// and the whole file is served. The full file goes to fasthttp as a sendfile
// (`ResponseControl.file_path`), because the transport always streams a deferred
// file from offset 0 and has no slice; a partial body is read into the
// connection buffer instead. The caller passes the path explicitly, because under
// `-prealloc` it may have had to copy it off the request arena. A path that cannot
// be read is a 500, because the handler promised a body the adapter cannot
// produce; a static middleware decides what a missing file means before the
// response is built.
fn write_file(mut out []u8, c &vix.Ctx, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, path string) {
	info := os.stat(path) or {
		eprintln('${err_prefix}cannot serve "${path}": ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		write_response(mut out, &fail, raw.method)
		return
	}
	size := info.size
	content_type := c.resp.content_type_or(c.resp.content_type)
	resolved_type := resolve_content_type(c.resp.headers, content_type, vix.mime_for(path))
	// Range applies to a plain 200 only: a status the handler chose, and a 204 or
	// 304, keep their own framing. `If-Range` makes it conditional on the validator
	// the client already holds, so a resumed download never appends the bytes of a
	// newer file to the prefix of an older one.
	if c.resp.status == 200 && !bodyless(c.resp.status) && if_range_holds(c, raw) {
		rng := parse_range(vix.request_header(raw.headers, vix.HeaderName.range.str()), size)
		match rng.kind {
			.partial {
				write_range(mut out, raw.method, c.resp.headers, resolved_type, rng, size, path)
				return
			}
			.unsatisfiable {
				head := Head{
					status:  416
					headers: c.resp.headers
					extra:   '${vix.HeaderName.content_range.str()}: bytes */${size}\r\n'
				}
				write_head(mut out, head)
				return
			}
			.none {}
		}
	}
	head := Head{
		status:       c.resp.status
		headers:      c.resp.headers
		content_type: resolved_type
		extra:        '${vix.HeaderName.accept_ranges.str()}: bytes\r\n'
		length:       size
	}
	write_head(mut out, head)
	// HEAD carries the length of the GET response and no body, and a bodyless
	// status has no body either, so neither asks the transport for the file.
	if !bodyless(c.resp.status) && !is_head(raw.method) && size > 0 {
		ctl.file_path = path
	}
}

// if_range_holds reports whether a request's `Range` may be honoured. An `If-Range`
// header makes the range conditional on the validator the client holds: when it
// does not name the current representation, the whole file is sent instead. A date
// is compared with the `Last-Modified` the handler wrote and an entity tag with its
// `ETag`, both as the handler spelled them, which is the comparison a client made
// when it stored the validator. An entity tag is compared strongly, so a weak tag —
// including the one the static middleware writes — never holds, and the client gets
// the whole representation rather than a slice of a file it cannot prove it already
// has.
fn if_range_holds(c &vix.Ctx, raw &vix.RawRequest) bool {
	guard := vix.request_header(raw.headers, vix.HeaderName.if_range.str())
	if guard == '' {
		return true
	}
	text := guard.trim_space()
	if text.starts_with('"') || text.starts_with('W/') {
		etag := vix.header_value(c.resp.headers, vix.HeaderName.etag.str())
		return etag != '' && !etag.starts_with('W/') && etag == text
	}
	modified := vix.header_value(c.resp.headers, vix.HeaderName.last_modified.str())
	return text == modified
}

// write_range answers a satisfiable byte range. A GET reads the slice before the
// head is written, so a read failure is still a 500 instead of a 206 whose
// `Content-Length` the body does not honour; a HEAD writes the head only.
fn write_range(mut out []u8, method []u8, headers []u8, content_type string, rng RangeSpec, size i64, path string) {
	last := rng.start + rng.length - 1
	head := Head{
		status:       206
		headers:      headers
		content_type: content_type
		extra:        '${vix.HeaderName.content_range.str()}: bytes ${rng.start}-${last}/${size}\r\n'
		length:       rng.length
	}
	// HEAD carries the head only, so it must not read the slice it will not send.
	if is_head(method) {
		write_head(mut out, head)
		return
	}
	body := read_file_range(path, rng.start, int(rng.length)) or {
		eprintln('${err_prefix}cannot read "${path}" bytes ${rng.start}-${last}: ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		write_response(mut out, &fail, method)
		return
	}
	write_head(mut out, head)
	out << body
}

// RangeKind is what a `Range` header asks the adapter for. `none` is also the
// answer to an absent, malformed or multi-range header, which a server may ignore
// and answer with the whole file.
enum RangeKind {
	none
	partial
	unsatisfiable
}

// RangeSpec is the resolved byte range: the first byte and how many bytes.
struct RangeSpec {
	kind   RangeKind
	start  i64
	length i64
}

// parse_range resolves one `Range: bytes=...` spec against a file size. A suffix
// range (`-N`) and an open-ended range (`N-`) are supported; a comma means
// multipart/byteranges, which needs a boundary generator, so it is ignored.
fn parse_range(header string, size i64) RangeSpec {
	unit := 'bytes='
	if header.len < unit.len || !strings.equal_fold(header[..unit.len], unit) {
		return RangeSpec{}
	}
	spec := header[unit.len..].trim_space()
	if spec.contains(',') {
		return RangeSpec{}
	}
	if size == 0 {
		return RangeSpec{
			kind: .unsatisfiable
		}
	}
	dash := spec.index('-') or { return RangeSpec{} }
	start_text := spec[..dash].trim_space()
	end_text := spec[dash + 1..].trim_space()
	if start_text == '' {
		suffix := strconv.parse_int(end_text, 10, 64) or { return RangeSpec{} }
		if suffix <= 0 {
			return RangeSpec{
				kind: .unsatisfiable
			}
		}
		if suffix >= size {
			return RangeSpec{
				kind:   .partial
				length: size
			}
		}
		return RangeSpec{
			kind:   .partial
			start:  size - suffix
			length: suffix
		}
	}
	first := strconv.parse_int(start_text, 10, 64) or { return RangeSpec{} }
	if first < 0 || first >= size {
		return RangeSpec{
			kind: .unsatisfiable
		}
	}
	mut last := size - 1
	if end_text != '' {
		end := strconv.parse_int(end_text, 10, 64) or { return RangeSpec{} }
		if end < first {
			return RangeSpec{
				kind: .unsatisfiable
			}
		}
		if end < last {
			last = end
		}
	}
	return RangeSpec{
		kind:   .partial
		start:  first
		length: last - first + 1
	}
}

// read_file_range reads `length` bytes starting at `start`. A short read is an
// error, so a 206 never promises more bytes than it carries.
fn read_file_range(path string, start i64, length int) ![]u8 {
	mut file := os.open(path)!
	defer {
		file.close()
	}
	mut body := []u8{len: length}
	n := file.read_bytes_into(u64(start), mut body)!
	if n != length {
		return error('short read: ${n} of ${length} bytes')
	}
	return body
}

// write_stream answers a `Stream` body. The head and every chunk go straight to
// the socket: a takeover connection must not leave bytes in the reactor's write
// buffer, because the reactor recycles that buffer without flushing it. `manual`
// hands the descriptor to the handler, which closes it when the producer returns;
// chunked framing is what tells the client where the body ends.
//
// A producer that returns early, fails or panics closes the connection without
// the terminator, so the client sees an incomplete body instead of a short one
// that looks complete.
//
// `arena` is the request scope under `-prealloc` and nil otherwise. The takeover
// path keeps it current while the producer runs, so the chunks it allocates are
// freed with the request; a path that appends a head to `out` leaves it first,
// because `out` is the connection buffer and must not live in the scope that is
// about to be freed. The caller frees the scope afterwards either way.
fn write_stream(mut out []u8, c &vix.Ctx, method []u8, req fasthttp.HttpRequest, mut ctl fasthttp.ResponseControl, arena voidptr) {
	produce := match c.resp.body {
		vix.Stream { c.resp.body.produce }
		else { vix.StreamProducer(unsafe { nil }) }
	}
	if isnil(produce) {
		eprintln('${err_prefix}a Stream response carries no producer')
		arena_leave(arena)
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the stream has no producer')
		write_response(mut out, &fail, method)
		return
	}
	// A HEAD and a bodyless status end at the empty line: the connection stays with
	// the reactor, so the response must not promise a close the adapter does not
	// perform.
	close := !bodyless(c.resp.status) && !is_head(method)
	head := Head{
		status:       c.resp.status
		headers:      c.resp.headers
		content_type: resolve_content_type(c.resp.headers, c.resp.content_type_or(c.resp.content_type),
			content_type_binary)
		chunked:      !bodyless(c.resp.status)
		close:        close
	}
	if !close {
		arena_leave(arena)
		write_head(mut out, head)
		return
	}
	ctl.takeover_mode = .manual
	mut conn := conn_from(req.client_conn_fd)
	mut head_bytes := []u8{cap: 512}
	write_head(mut head_bytes, head)
	conn.write(head_bytes) or {
		eprintln('${err_prefix}cannot write a stream head: ${err.msg()}')
		conn.close() or {}
		return
	}
	mut writer := ConnWriter{
		conn: &conn
	}
	if produce_guarded(mut writer, produce) {
		conn.write(stream_terminator.bytes()) or {}
	}
	conn.close() or {}
}

// ConnWriter is the adapter's `io.Writer` for a stream body: it frames each chunk
// the producer writes and pushes it to the connection immediately. The framing
// buffer is reused across chunks, so a chunk costs one write and no allocation.
struct ConnWriter {
mut:
	conn &net.TcpConn = unsafe { nil }
	buf  []u8
}

// write sends one chunk and reports it as written. The size is framed in
// hexadecimal, which is what chunked encoding requires; a zero-length chunk would
// terminate the body, so it is not written at all. The write is either complete
// or an error, which is what lets a producer ignore the count.
fn (mut w ConnWriter) write(chunk []u8) !int {
	if chunk.len == 0 {
		return 0
	}
	w.buf.clear()
	put_hex(mut w.buf, chunk.len)
	w.buf << `\r`
	w.buf << `\n`
	unsafe { w.buf.push_many(chunk.data, chunk.len) }
	w.buf << `\r`
	w.buf << `\n`
	w.conn.write(w.buf)!
	return chunk.len
}

// produce_guarded runs the producer under a recover frame and reports whether it
// returned instead of panicking. A panic after the head is on the wire cannot
// become an error response — the status line is already sent — so the caller
// closes the connection, and the missing terminator is how the client learns the
// body is incomplete.
fn produce_guarded(mut writer ConnWriter, produce vix.StreamProducer) bool {
	mut completed := false
	stream_frame(mut writer, produce, &completed)
	return completed
}

// stream_frame is the recover frame of `produce_guarded`: `recover()` must be
// called directly in a `defer` block, and a function that recovers returns the
// zero value of its result type, so the outcome travels through a pointer.
fn stream_frame(mut writer ConnWriter, produce vix.StreamProducer, completed &bool) {
	defer {
		if msg := recover() {
			eprintln('${err_prefix}panic in a stream producer: ${msg}')
		}
	}
	mut out := io.Writer(&writer)
	produce(mut out) or {
		eprintln('${err_prefix}stream producer failed: ${err.msg()}')
		return
	}
	unsafe {
		*completed = true
	}
}

// conn_from builds the `net.TcpConn` of a taken connection from the descriptor
// the transport owns. It is a value, so the adapter's wrapper and a stream writer
// each hold their own copy and a normal request allocates no connection. The
// descriptor stays non-blocking: `TcpConn.write` applies its write timeout only
// when `send` reports it would block, which never happens on a blocking socket, so
// a stalled client would hold the worker forever.
fn conn_from(fd int) net.TcpConn {
	net.set_blocking(fd, false) or {}
	return net.TcpConn{
		sock:          net.TcpSocket{
			Socket: net.Socket{
				handle: fd
			}
		}
		handle:        fd
		is_blocking:   false
		read_timeout:  stream_write_timeout
		write_timeout: stream_write_timeout
	}
}

// put_hex appends the lowercase hexadecimal spelling of `n` without leading
// zeros, which is the chunk-size field of chunked framing.
fn put_hex(mut out []u8, n int) {
	mut digits := [16]u8{}
	mut i := digits.len
	mut value := n
	for value > 0 {
		i--
		digit := u8(value & 0xf)
		digits[i] = if digit < 10 { digit + `0` } else { digit + (`a` - 10) }
		value >>= 4
	}
	if i == digits.len {
		out << `0`
		return
	}
	out << digits[i..]
}

// head_size returns the number of bytes `put_head` writes. It is the pass that
// sees every header before the write, so a header with a line break is dropped
// and reported here, once.
fn head_size(head Head) int {
	line := status_line(head.status)
	// "HTTP/1.1 " status " " phrase CRLF, unless the table already has the whole line
	mut size := if line != '' {
		line.len
	} else {
		9 + decimal_len(i64(head.status)) + 1 + reason(head.status).len + 2
	}
	size += head.headers.len
	if head.content_type != '' {
		size += content_type_prefix.len + head.content_type.len + 2
	}
	size += head.extra.len
	if !bodyless(head.status) {
		if head.chunked {
			size += chunked_header.len
		} else {
			size += content_length_prefix.len + decimal_len(head.length) + 2
		}
	}
	if head.close {
		size += close_header.len
	}
	return size + 2 // the empty line before the body
}

// put_head writes the status line, the headers the adapter keeps, the framing and
// the empty line into `out` at `at`, and returns the offset after them. The
// caller has reserved the space `head_size` reported.
fn put_head(out []u8, at int, head Head) int {
	mut pos := at
	unsafe {
		line := status_line(head.status)
		if line != '' {
			pos = put_bytes(out, pos, line)
		} else {
			pos = put_bytes(out, pos, 'HTTP/1.1 ')
			pos = put_decimal(out, pos, i64(head.status))
			pos = put_bytes(out, pos, ' ')
			pos = put_bytes(out, pos, reason(head.status))
			pos = put_bytes(out, pos, '\r\n')
		}
		pos = put_bytes(out, pos, head.headers.bytestr())
		if head.content_type != '' {
			pos = put_bytes(out, pos, content_type_prefix)
			pos = put_bytes(out, pos, head.content_type)
			pos = put_bytes(out, pos, '\r\n')
		}
		pos = put_bytes(out, pos, head.extra)
		if !bodyless(head.status) {
			if head.chunked {
				pos = put_bytes(out, pos, chunked_header)
			} else {
				pos = put_bytes(out, pos, content_length_prefix)
				pos = put_decimal(out, pos, head.length)
				pos = put_bytes(out, pos, '\r\n')
			}
		}
		if head.close {
			pos = put_bytes(out, pos, close_header)
		}
		pos = put_bytes(out, pos, '\r\n')
	}
	return pos
}

// put_bytes copies `s` into `out` at `at` and returns the offset after it. The
// caller has already reserved the space, so this is a plain copy with no growth
// check and no temporary array.
@[direct_array_access; inline; unsafe]
fn put_bytes(out []u8, at int, s string) int {
	if s != '' {
		unsafe { vmemcpy(&u8(out.data) + at, s.str, s.len) }
	}
	return at + s.len
}

// put_decimal writes `n` in decimal at `at` and returns the offset after it. The
// caller has already reserved the space, so the write is unchecked. The magnitude
// is unsigned so `min_i64` formats correctly.
@[direct_array_access; inline; unsafe]
fn put_decimal(out []u8, at int, n i64) int {
	mut magnitude := u64(n)
	mut pos := at
	if n < 0 {
		out[pos] = `-`
		pos++
		magnitude = u64(0) - magnitude
	}
	if magnitude == 0 {
		out[pos] = `0`
		return pos + 1
	}
	mut digits := [20]u8{} // max_u64 is 20 digits
	mut i := digits.len
	mut x := magnitude
	for x != 0 {
		i--
		digits[i] = u8(x % 10) + u8(`0`)
		x /= 10
	}
	count := digits.len - i
	unsafe { vmemcpy(&u8(out.data) + pos, &digits[i], count) }
	return pos + count
}

// decimal_len returns the number of bytes `put_decimal` writes for `n`.
@[inline]
fn decimal_len(n i64) int {
	mut magnitude := u64(n)
	mut sign := 0
	if n < 0 {
		sign = 1
		magnitude = u64(0) - magnitude
	}
	mut count := 1
	mut x := magnitude
	for x >= 10 {
		x /= 10
		count++
	}
	return sign + count
}

// bodyless reports whether the status is terminated by the header section: a 204
// and a 304 carry neither a body nor a framing header.
@[inline]
fn bodyless(status int) bool {
	return status == 204 || status == 304
}

// is_head reports whether the request method is HEAD without allocating a string
// for every response.
@[inline]
fn is_head(method []u8) bool {
	return method.len == 4 && method[0] == `H` && method[1] == `E` && method[2] == `A`
		&& method[3] == `D`
}

// resolve_content_type picks the `Content-Type` the adapter writes: the value the
// response carries, then the one a handler set in the block, then the adapter's
// default. The block is scanned only when the response carries none, which is
// the file and stream path, not the hot in-memory one.
fn resolve_content_type(headers []u8, preferred string, fallback string) string {
	if preferred != '' {
		return preferred
	}
	if has_header(headers, vix.HeaderName.content_type.str()) {
		return ''
	}
	return fallback
}

// has_header reports whether the raw block carries `name`, compared
// case-insensitively.
fn has_header(headers []u8, name string) bool {
	mut at := 0
	for at < headers.len {
		mut end := at
		for end + 1 < headers.len {
			if headers[end] == `\r` && headers[end + 1] == `\n` {
				break
			}
			end++
		}
		if end - at > name.len && headers[at + name.len] == `:` {
			mut ok := true
			for i in 0 .. name.len {
				c := headers[at + i]
				lowered := if c >= `A` && c <= `Z` { c + 32 } else { c }
				n := if name[i] >= `A` && name[i] <= `Z` { name[i] + 32 } else { name[i] }
				if lowered != n {
					ok = false
					break
				}
			}
			if ok {
				return true
			}
		}
		at = end + 2
	}
	return false
}

// reason returns the reason phrase of a status code. An unknown code gets a
// generic phrase, which is valid: the phrase is advisory and clients read the
// number.
// status_line returns the whole status line of a code the adapter knows as one
// constant string, so a common response copies seventeen bytes once instead of
// assembling the line from five pieces and looking the reason up. A code outside
// the table is assembled by `put_head`, because its reason is `Unknown`.
fn status_line(status int) string {
	return match status {
		100 { 'HTTP/1.1 100 Continue\r\n' }
		200 { 'HTTP/1.1 200 OK\r\n' }
		201 { 'HTTP/1.1 201 Created\r\n' }
		202 { 'HTTP/1.1 202 Accepted\r\n' }
		204 { 'HTTP/1.1 204 No Content\r\n' }
		206 { 'HTTP/1.1 206 Partial Content\r\n' }
		301 { 'HTTP/1.1 301 Moved Permanently\r\n' }
		302 { 'HTTP/1.1 302 Found\r\n' }
		304 { 'HTTP/1.1 304 Not Modified\r\n' }
		307 { 'HTTP/1.1 307 Temporary Redirect\r\n' }
		308 { 'HTTP/1.1 308 Permanent Redirect\r\n' }
		400 { 'HTTP/1.1 400 Bad Request\r\n' }
		401 { 'HTTP/1.1 401 Unauthorized\r\n' }
		403 { 'HTTP/1.1 403 Forbidden\r\n' }
		404 { 'HTTP/1.1 404 Not Found\r\n' }
		405 { 'HTTP/1.1 405 Method Not Allowed\r\n' }
		409 { 'HTTP/1.1 409 Conflict\r\n' }
		413 { 'HTTP/1.1 413 Payload Too Large\r\n' }
		415 { 'HTTP/1.1 415 Unsupported Media Type\r\n' }
		416 { 'HTTP/1.1 416 Range Not Satisfiable\r\n' }
		422 { 'HTTP/1.1 422 Unprocessable Content\r\n' }
		429 { 'HTTP/1.1 429 Too Many Requests\r\n' }
		431 { 'HTTP/1.1 431 Request Header Fields Too Large\r\n' }
		500 { 'HTTP/1.1 500 Internal Server Error\r\n' }
		501 { 'HTTP/1.1 501 Not Implemented\r\n' }
		502 { 'HTTP/1.1 502 Bad Gateway\r\n' }
		503 { 'HTTP/1.1 503 Service Unavailable\r\n' }
		504 { 'HTTP/1.1 504 Gateway Timeout\r\n' }
		else { '' }
	}
}

fn reason(status int) string {
	return match status {
		100 { 'Continue' }
		200 { 'OK' }
		201 { 'Created' }
		202 { 'Accepted' }
		204 { 'No Content' }
		206 { 'Partial Content' }
		301 { 'Moved Permanently' }
		302 { 'Found' }
		304 { 'Not Modified' }
		307 { 'Temporary Redirect' }
		308 { 'Permanent Redirect' }
		400 { 'Bad Request' }
		401 { 'Unauthorized' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		405 { 'Method Not Allowed' }
		409 { 'Conflict' }
		413 { 'Payload Too Large' }
		415 { 'Unsupported Media Type' }
		416 { 'Range Not Satisfiable' }
		422 { 'Unprocessable Content' }
		429 { 'Too Many Requests' }
		431 { 'Request Header Fields Too Large' }
		500 { 'Internal Server Error' }
		501 { 'Not Implemented' }
		502 { 'Bad Gateway' }
		503 { 'Service Unavailable' }
		504 { 'Gateway Timeout' }
		else { 'Unknown' }
	}
}
