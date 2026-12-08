module fast

import fasthttp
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
	status  int
	headers []vix.HeaderKV
	length  i64
	chunked bool
	close   bool
}

// write_response serializes a response whose body is in memory. The whole
// response is sized first and written in one pass: a single capacity check, then
// one copy per part. No intermediate string is built, so a response allocates
// only when the connection's buffer has to grow.
//
// A `File` and a `Stream` have their own writers, because neither body is in
// memory; a `Response` whose body is one of them reaches this function only as a
// replacement it built itself.
fn write_response(mut out []u8, response vix.Response, method []u8) {
	body := match response.body {
		vix.Text { response.body.value }
		else { '' }
	}
	head := Head{
		status:  response.status
		headers: response.headers
		length:  i64(body.len)
	}
	// A 204 and a 304 are terminated by the header section and must not carry a
	// body. The check is on the final status, so a replacement response keeps its
	// own framing.
	with_body := !bodyless(response.status) && !is_head(method)
	size := head_size(head) + if with_body { body.len } else { 0 }
	out.ensure_cap(out.len + size)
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
fn write_file(mut out []u8, response vix.Response, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, path string) {
	info := os.stat(path) or {
		eprintln('${err_prefix}cannot serve "${path}": ${err.msg()}')
		write_response(mut out, vix.text('the file cannot be read').status(500), raw.method)
		return
	}
	size := info.size
	headers := with_default_type(response.headers, mime_for(path))
	// Range applies to a plain 200 only: a status the handler chose, and a 204 or
	// 304, keep their own framing.
	if response.status == 200 && !bodyless(response.status) {
		rng := parse_range(vix.request_header(raw.headers, vix.HeaderName.range.str()), size)
		match rng.kind {
			.partial {
				write_range(mut out, raw.method, headers, rng, size, path)
				return
			}
			.unsatisfiable {
				head := Head{
					status:  416
					headers: with_header(headers, vix.HeaderName.content_range.str(), 'bytes */${size}')
				}
				write_head(mut out, head)
				return
			}
			.none {}
		}
	}
	head := Head{
		status:  response.status
		headers: with_header(headers, vix.HeaderName.accept_ranges.str(), 'bytes')
		length:  size
	}
	write_head(mut out, head)
	// HEAD carries the length of the GET response and no body, and a bodyless
	// status has no body either, so neither asks the transport for the file.
	if !bodyless(response.status) && !is_head(raw.method) && size > 0 {
		ctl.file_path = path
	}
}

// write_range answers a satisfiable byte range. A GET reads the slice before the
// head is written, so a read failure is still a 500 instead of a 206 whose
// `Content-Length` the body does not honour; a HEAD writes the head only.
fn write_range(mut out []u8, method []u8, headers []vix.HeaderKV, rng RangeSpec, size i64, path string) {
	last := rng.start + rng.length - 1
	head := Head{
		status:  206
		headers: with_header(headers, vix.HeaderName.content_range.str(), 'bytes ${rng.start}-${last}/${size}')
		length:  rng.length
	}
	// HEAD carries the head only, so it must not read the slice it will not send.
	if is_head(method) {
		write_head(mut out, head)
		return
	}
	body := read_file_range(path, rng.start, int(rng.length)) or {
		eprintln('${err_prefix}cannot read "${path}" bytes ${rng.start}-${last}: ${err.msg()}')
		write_response(mut out, vix.text('the file cannot be read').status(500), method)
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

// with_header returns `headers` with `name` set to `value`, replacing an existing
// value case-insensitively so the response carries the header once.
fn with_header(headers []vix.HeaderKV, name string, value string) []vix.HeaderKV {
	mut out := []vix.HeaderKV{cap: headers.len + 1}
	mut replaced := false
	for header in headers {
		if strings.equal_fold(header.key, name) {
			if !replaced {
				out << vix.HeaderKV{
					key:   header.key
					value: value
				}
				replaced = true
			}
			continue
		}
		out << header
	}
	if !replaced {
		out << vix.HeaderKV{
			key:   name
			value: value
		}
	}
	return out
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
fn write_stream(mut out []u8, response vix.Response, method []u8, req fasthttp.HttpRequest, mut ctl fasthttp.ResponseControl, arena voidptr) {
	produce := match response.body {
		vix.Stream { response.body.produce }
		else { vix.StreamProducer(unsafe { nil }) }
	}
	if produce == unsafe { nil } {
		eprintln('${err_prefix}a Stream response carries no producer')
		arena_leave(arena)
		write_response(mut out, vix.text('the stream has no producer').status(500), method)
		return
	}
	// A HEAD and a bodyless status end at the empty line: the connection stays with
	// the reactor, so the response must not promise a close the adapter does not
	// perform.
	close := !bodyless(response.status) && !is_head(method)
	head := Head{
		status:  response.status
		headers: with_default_type(response.headers, content_type_binary)
		chunked: !bodyless(response.status)
		close:   close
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
		conn: conn
	}
	if produce_guarded(mut writer, produce) {
		conn.write(stream_terminator.bytes()) or {}
	}
	conn.close() or {}
}

// ConnWriter is the adapter's `vix.StreamWriter`: it frames each chunk the
// producer writes and pushes it to the connection immediately. The framing buffer
// is reused across chunks, so a chunk costs one write and no allocation.
struct ConnWriter {
mut:
	conn &net.TcpConn = unsafe { nil }
	buf  []u8
}

// write sends one chunk. The size is framed in hexadecimal, which is what chunked
// encoding requires; a zero-length chunk would terminate the body, so it is not
// written at all.
fn (mut w ConnWriter) write(chunk []u8) ! {
	if chunk.len == 0 {
		return
	}
	w.buf.clear()
	put_hex(mut w.buf, chunk.len)
	w.buf << `\r`
	w.buf << `\n`
	unsafe { w.buf.push_many(chunk.data, chunk.len) }
	w.buf << `\r`
	w.buf << `\n`
	w.conn.write(w.buf)!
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
	mut out := vix.StreamWriter(writer)
	produce(mut out) or {
		eprintln('${err_prefix}stream producer failed: ${err.msg()}')
		return
	}
	unsafe {
		*completed = true
	}
}

// conn_from wraps the connection descriptor in a `net.TcpConn` so a stream can
// write to it. The descriptor stays non-blocking: `TcpConn.write` applies its
// write timeout only when `send` reports it would block, which never happens on a
// blocking socket, so a stalled client would hold the worker forever.
fn conn_from(fd int) &net.TcpConn {
	net.set_blocking(fd, false) or {}
	return &net.TcpConn{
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
	phrase := reason(head.status)
	mut size := 9 + decimal_len(i64(head.status)) + 1 + phrase.len + 2 // "HTTP/1.1 " status " " phrase CRLF
	for header in head.headers {
		if !valid_header(header.key, header.value) {
			eprintln('${err_prefix}skipping a response header with a line break')
			continue
		}
		if transport_header(header.key) {
			continue
		}
		size += header.key.len + 2 + header.value.len + 2 // name ": " value CRLF
	}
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
		pos = put_bytes(out, pos, 'HTTP/1.1 ')
		pos = put_decimal(out, pos, i64(head.status))
		pos = put_bytes(out, pos, ' ')
		pos = put_bytes(out, pos, reason(head.status))
		pos = put_bytes(out, pos, '\r\n')
		for header in head.headers {
			if !valid_header(header.key, header.value) || transport_header(header.key) {
				continue
			}
			pos = put_bytes(out, pos, header.key)
			pos = put_bytes(out, pos, ': ')
			pos = put_bytes(out, pos, header.value)
			pos = put_bytes(out, pos, '\r\n')
		}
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

// with_default_type returns `headers` with a `Content-Type` added when the
// response carries none. A header the handler set always wins, so the media type
// has one source of truth.
fn with_default_type(headers []vix.HeaderKV, default string) []vix.HeaderKV {
	for header in headers {
		if strings.equal_fold(header.key, vix.HeaderName.content_type.str()) {
			return headers
		}
	}
	mut out := []vix.HeaderKV{cap: headers.len + 1}
	out << headers
	out << vix.HeaderKV{
		key:   vix.HeaderName.content_type.str()
		value: default
	}
	return out
}

// transport_header reports whether the adapter owns the header, so a value a
// handler set cannot contradict what the transport writes: `Content-Length` is
// always the real length, `Transfer-Encoding` would ask for a framing the writer
// does not produce (and next to a `Content-Length` it is a smuggling pair), and
// the connection lifetime is `ResponseControl.should_close`, not a header.
fn transport_header(key string) bool {
	return strings.equal_fold(key, vix.HeaderName.content_length.str())
		|| strings.equal_fold(key, vix.HeaderName.transfer_encoding.str())
		|| strings.equal_fold(key, vix.HeaderName.connection.str())
}

// valid_header rejects a name or a value that contains a line break. A `\r\n` in
// either one is response splitting, and the serializer is the last place that can
// see every header, including the ones middleware added.
fn valid_header(key string, value string) bool {
	return !key.contains('\r') && !key.contains('\n') && !value.contains('\r')
		&& !value.contains('\n')
}

// reason returns the reason phrase of a status code. An unknown code gets a
// generic phrase, which is valid: the phrase is advisory and clients read the
// number.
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
