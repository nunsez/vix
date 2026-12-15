module fast

import fasthttp
import io
import net
import os
import strconv
import strings
import time
import vix
import vix.adapter.kit

const content_type_binary = 'application/octet-stream'
const stream_terminator = '0\r\n\r\n'

// range_memory_limit is the largest range body the adapter buffers in memory.
// A larger range is streamed directly to the socket, because fasthttp can
// sendfile only from offset zero and buffering an arbitrary range lets one
// request allocate the size of the file.
const range_memory_limit = 64 * 1024

// range_chunk_size is the read buffer used while streaming a large range.
const range_chunk_size = 64 * 1024

// stream_write_timeout bounds one write of a stream. The connection descriptor
// stays non-blocking, so a client that stops reading cannot hold a worker
// forever: the timeout turns it into an error the producer sees.
const stream_write_timeout = 30 * time.second

// write_file answers a `File` body. A plain `200` that carries a satisfiable
// single `Range` is answered as a `206` with the requested bytes; an
// unsatisfiable range is a `416`; a malformed or multi-range header is ignored
// and the whole file is served. The full file goes to fasthttp as a sendfile
// (`ResponseControl.file_path`), because the transport always streams a deferred
// file from offset 0 and has no slice; a small partial body is read into the
// connection buffer, while a range over `range_memory_limit` streams directly to
// the socket and closes the connection. The caller passes the path explicitly, because under
// `-prealloc` it may have had to copy it off the request arena. A path that cannot
// be read is a 500, because the handler promised a body the adapter cannot
// produce; a static middleware decides what a missing file means before the
// response is built. `date` is the complete `Date: ...\r\n` line from the worker.
fn write_file(mut out []u8, c &vix.Ctx, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, path string, date string) {
	info := os.stat(path) or {
		eprintln('${err_prefix}cannot serve "${path}": ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, raw.method, date)
		return
	}
	size := info.size
	content_type := c.resp.content_type_or(c.resp.content_type)
	resolved_type := kit.resolve_content_type(c.resp.headers, content_type, vix.mime_for(path))
	// Range applies to a plain 200 only: a status the handler chose, and a 204 or
	// 304, keep their own framing. `If-Range` makes it conditional on the validator
	// the client already holds, so a resumed download never appends the bytes of a
	// newer file to the prefix of an older one.
	if c.resp.status == 200 && !kit.bodyless(c.resp.status) && if_range_holds(c, raw) {
		rng := parse_range(vix.request_header(raw.headers, vix.HeaderName.range.str()), size)
		match rng.kind {
			.partial {
				if !kit.is_head(raw.method) && rng.length > range_memory_limit {
					write_range_stream(mut out, raw, mut ctl, c.resp.headers, resolved_type, rng,
						size, path, date)
					return
				}
				write_range(mut out, raw.method, c.resp.headers, resolved_type, rng, size, path, date)
				return
			}
			.unsatisfiable {
				head := kit.Head{
					status:  416
					headers: c.resp.headers
					extra:   '${vix.HeaderName.content_range.str()}: bytes */${size}\r\n'
					date:    date
				}
				kit.write_head(mut out, head)
				return
			}
			.none {}
		}
	}
	head := kit.Head{
		status:       c.resp.status
		headers:      c.resp.headers
		content_type: resolved_type
		extra:        '${vix.HeaderName.accept_ranges.str()}: bytes\r\n'
		date:         date
		length:       size
	}
	kit.write_head(mut out, head)
	// HEAD carries the length of the GET response and no body, and a bodyless
	// status has no body either, so neither asks the transport for the file.
	if !kit.bodyless(c.resp.status) && !kit.is_head(raw.method) && size > 0 {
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
fn write_range(mut out []u8, method []u8, headers []u8, content_type string, rng RangeSpec, size i64, path string, date string) {
	last := rng.start + rng.length - 1
	head := kit.Head{
		status:       206
		headers:      headers
		content_type: content_type
		extra:        '${vix.HeaderName.content_range.str()}: bytes ${rng.start}-${last}/${size}\r\n'
		date:         date
		length:       rng.length
	}
	// HEAD carries the head only, so it must not read the slice it will not send.
	if kit.is_head(method) {
		kit.write_head(mut out, head)
		return
	}
	body := read_file_range(path, rng.start, int(rng.length)) or {
		eprintln('${err_prefix}cannot read "${path}" bytes ${rng.start}-${last}: ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, method, date)
		return
	}
	kit.write_head(mut out, head)
	out << body
}

// write_range_stream answers a range too large to buffer by writing the head and
// the file slice straight to the connection in fixed-size pieces. The response is
// marked `.reusable` with `should_close`, so the reactor removes the descriptor
// from its loop and closes it after this handler returns; the writer itself never
// closes the descriptor, because the reactor still has to detach it. The head
// carries `Connection: close` so the client knows the connection ends here. The
// file is opened before the head is written, so an open failure is still a 500 and
// not a broken 206.
fn write_range_stream(mut out []u8, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, headers []u8, content_type string, rng RangeSpec, size i64, path string, date string) {
	if raw.conn == vix.Conn(unsafe { nil }) {
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, raw.method, date)
		return
	}
	mut file := os.open(path) or {
		eprintln('${err_prefix}cannot serve "${path}": ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, raw.method, date)
		return
	}
	defer {
		file.close()
	}
	last := rng.start + rng.length - 1
	head := kit.Head{
		status:       206
		headers:      headers
		content_type: content_type
		extra:        '${vix.HeaderName.content_range.str()}: bytes ${rng.start}-${last}/${size}\r\n'
		date:         date
		length:       rng.length
		close:        true
	}
	ctl.takeover_mode = .reusable
	ctl.should_close = true
	mut conn := raw.conn
	mut head_bytes := []u8{cap: 512}
	kit.write_head(mut head_bytes, head)
	conn.write(head_bytes) or {
		eprintln('${err_prefix}cannot write a range head: ${err.msg()}')
		return
	}
	mut buf := []u8{len: range_chunk_size}
	mut remaining := rng.length
	mut offset := rng.start
	for remaining > 0 {
		n := if remaining < i64(buf.len) { int(remaining) } else { buf.len }
		mut chunk := unsafe { buf[..n] }
		read := file.read_bytes_into(u64(offset), mut chunk) or {
			eprintln('${err_prefix}cannot read "${path}" bytes ${offset}-${last}: ${err.msg()}')
			return
		}
		if read != n {
			eprintln('${err_prefix}cannot read "${path}" bytes ${offset}-${last}: short read: ${read} of ${n} bytes')
			return
		}
		conn.write(chunk) or {
			eprintln('${err_prefix}cannot write a range body: ${err.msg()}')
			return
		}
		offset += i64(read)
		remaining -= i64(read)
	}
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
// buffer, because the reactor recycles that buffer without flushing it. The
// response is marked `.reusable` with `should_close`, so the reactor detaches and
// closes the descriptor after the producer returns; the writer never closes it
// itself. Chunked framing is what tells the client where the body ends.
//
// A producer that returns early, fails or panics closes the connection without
// the terminator, so the client sees an incomplete body instead of a short one
// that looks complete.
//
// `arena` is the request scope under `-prealloc` and nil otherwise. The takeover
// path keeps it current while the producer runs, so the chunks it allocates are
// freed with the request; a path that appends a head to `out` leaves it first,
// because `out` is the connection buffer and must not live in the scope that is
// about to be freed. The caller frees the scope afterwards either way. `date` is
// the complete `Date: ...\r\n` line from the worker.
fn write_stream(mut out []u8, c &vix.Ctx, method []u8, req fasthttp.HttpRequest, mut ctl fasthttp.ResponseControl, arena voidptr, date string) {
	produce := match c.resp.body {
		vix.Stream { c.resp.body.produce }
		else { vix.StreamProducer(unsafe { nil }) }
	}
	if isnil(produce) {
		eprintln('${err_prefix}a Stream response carries no producer')
		kit.arena_leave(arena)
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the stream has no producer')
		kit.write_response_dated(mut out, &fail, method, date)
		return
	}
	// A HEAD and a bodyless status end at the empty line: the connection stays with
	// the reactor, so the response must not promise a close the adapter does not
	// perform.
	close := !kit.bodyless(c.resp.status) && !kit.is_head(method)
	head := kit.Head{
		status:       c.resp.status
		headers:      c.resp.headers
		content_type: kit.resolve_content_type(c.resp.headers, c.resp.content_type_or(c.resp.content_type),
			content_type_binary)
		date:         date
		chunked:      close
		close:        close
	}
	if !close {
		kit.arena_leave(arena)
		kit.write_head(mut out, head)
		return
	}
	if req.client_conn_fd <= 0 {
		kit.arena_leave(arena)
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the stream has no connection')
		kit.write_response_dated(mut out, &fail, method, date)
		return
	}
	ctl.takeover_mode = .reusable
	ctl.should_close = true
	mut conn := conn_from(req.client_conn_fd)
	mut head_bytes := []u8{cap: 512}
	kit.write_head(mut head_bytes, head)
	conn.write(head_bytes) or {
		eprintln('${err_prefix}cannot write a stream head: ${err.msg()}')
		return
	}
	mut writer := ConnWriter{
		conn: &conn
	}
	if produce_guarded(mut writer, produce) {
		conn.write(stream_terminator.bytes()) or {}
	}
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
