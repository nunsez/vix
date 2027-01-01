module fast

import fasthttp
import io
import net
import os
import time
import vix
import vix.adapter.kit
import vix.internal.bytes as vbytes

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

// write_file answers a whole-file `File` body from a path. The range-aware
// entry point is write_file_body; this wrapper keeps the adapter tests and the
// callers that build a whole-file response compact.
fn write_file(mut out []u8, c &vix.Ctx, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, path string, date string) {
	mut scratch := kit.Worker{}
	write_file_body(mut out, c, raw, mut ctl, vix.File{
		path: path
	}, date, mut scratch)
}

// write_file_body answers a `File` body. A body that is the whole file goes to
// fasthttp as a sendfile (`ResponseControl.file_path`), because the transport
// streams a deferred file only from offset 0; every slice, whether selected by
// the handler or by a request `Range`, is resolved through the shared plan, read
// into the connection buffer when small and streamed directly to the socket with
// `Connection: close` when larger than `range_memory_limit`. Invalid bounds and a
// missing file are a 500 before the head is written.
// `date` is the complete `Date: ...\r\n` line from the worker.
fn write_file_body(mut out []u8, c &vix.Ctx, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, file vix.File, date string, mut scratch kit.Worker) {
	info := os.stat(file.path) or {
		eprintln('${err_prefix}cannot serve "${file.path}": ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, raw.method, date)
		return
	}
	size := info.size
	plan := kit.plan_file(c, raw, &file, size) or {
		eprintln('${err_prefix}invalid file range for "${file.path}": ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file range is invalid')
		kit.write_response_dated(mut out, &fail, raw.method, date)
		return
	}
	content_type := c.resp.content_type_or(c.resp.content_type)
	resolved_type := kit.resolve_content_type(c.resp.headers, content_type, vix.mime_for(file.path))
	// A generated 416 carries no representation type; a handler-chosen status
	// keeps the type of its File body.
	body_type := if plan.unsatisfiable { '' } else { resolved_type }
	// A HEAD, a bodyless status, an empty file and an empty slice end at the
	// empty line, so none of them reads the file or asks for a sendfile.
	if kit.bodyless(plan.status) || kit.is_head(raw.method) || plan.length == 0 {
		head := kit.Head{
			status:        plan.status
			headers:       c.resp.headers
			content_type:  body_type
			extra:         kit.file_headers(plan)
			content_range: plan.content_range
			date:          date
			length:        plan.length
		}
		kit.write_head(mut out, head)
		return
	}
	if plan.start == 0 && plan.length == size {
		head := kit.Head{
			status:        plan.status
			headers:       c.resp.headers
			content_type:  body_type
			extra:         kit.file_headers(plan)
			content_range: plan.content_range
			date:          date
			length:        plan.length
		}
		kit.write_head(mut out, head)
		ctl.file_path = file.path
		return
	}
	if plan.length > range_memory_limit {
		write_range_stream(mut out, raw, mut ctl, c.resp.headers, body_type, plan, file.path,
			date, mut scratch)
		return
	}
	write_range(mut out, raw.method, c.resp.headers, body_type, plan, file.path, date)
}

// write_range answers a small file slice, keeping the plan's status (200 for a
// handler-selected slice, 206 for a partial response, 416 for a handler-chosen
// body). A GET reads the slice before the head is written, so a read failure is
// still a 500 instead of a response whose `Content-Length` the body does not
// honour; a HEAD writes the head only.
fn write_range(mut out []u8, method []u8, headers []u8, content_type string, plan kit.FilePlan, path string, date string) {
	last := plan.start + plan.length - 1
	head := kit.Head{
		status:        plan.status
		headers:       headers
		content_type:  content_type
		extra:         kit.file_headers(plan)
		content_range: plan.content_range
		date:          date
		length:        plan.length
	}
	// HEAD carries the head only, so it must not read the slice it will not send.
	if kit.is_head(method) {
		kit.write_head(mut out, head)
		return
	}
	body := read_file_range(path, plan.start, int(plan.length)) or {
		eprintln('${err_prefix}cannot read "${path}" bytes ${plan.start}-${last}: ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, method, date)
		return
	}
	kit.write_head(mut out, head)
	out << body
}

// write_range_stream answers a slice too large to buffer by writing the head and
// the file slice straight to the connection in fixed-size pieces. The response is
// marked `.reusable` with `should_close`, so the reactor removes the descriptor
// from its loop and closes it after this handler returns; the writer itself never
// closes the descriptor, because the reactor still has to detach it. The head
// carries `Connection: close` so the client knows the connection ends here. The
// file is opened and positioned before the head is written, so an open or seek
// failure is still a 500 and not a broken response.
fn write_range_stream(mut out []u8, raw &vix.RawRequest, mut ctl fasthttp.ResponseControl, headers []u8, content_type string, plan kit.FilePlan, path string, date string, mut scratch kit.Worker) {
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
	file.seek(plan.start, .start) or {
		eprintln('${err_prefix}cannot seek "${path}" to ${plan.start}: ${err.msg()}')
		mut fail := vix.Ctx{}
		fail.resp.status = 500
		fail.resp.text('the file cannot be read')
		kit.write_response_dated(mut out, &fail, raw.method, date)
		return
	}
	last := plan.start + plan.length - 1
	head := kit.Head{
		status:        plan.status
		headers:       headers
		content_type:  content_type
		extra:         kit.file_headers(plan)
		content_range: plan.content_range
		date:          date
		length:        plan.length
		close:         true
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
	buf := scratch.file_buffer(range_chunk_size)
	mut remaining := plan.length
	mut offset := plan.start
	for remaining > 0 {
		n := if remaining < i64(buf.len) { int(remaining) } else { buf.len }
		mut chunk := unsafe { buf[..n] }
		read := file.read(mut chunk) or {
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

// read_file_range reads `length` bytes starting at `start`. A short read is an
// error, so a ranged response never promises more bytes than it carries.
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
// that looks complete. `date` is the complete `Date: ...\r\n` line from the worker.
fn write_stream(mut out []u8, c &vix.Ctx, method []u8, req fasthttp.HttpRequest, mut ctl fasthttp.ResponseControl, date string) {
	produce := match c.resp.body {
		vix.Stream { c.resp.body.produce }
		else { vix.StreamProducer(unsafe { nil }) }
	}
	if isnil(produce) {
		eprintln('${err_prefix}a Stream response carries no producer')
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
		kit.write_head(mut out, head)
		return
	}
	if req.client_conn_fd <= 0 {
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
	vbytes.append_hex_lower(mut w.buf, chunk.len)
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
