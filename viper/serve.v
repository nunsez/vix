module viper

import net
import sync.stdatomic
import vix
import vix.adapter.kit

// ConnState is the request a connection fills. It lives on the heap because the
// context keeps a pointer to it for the duration of the handler call.
struct ConnState {
mut:
	raw vix.RawRequest
}

// serve_conn runs one connection until it closes: it reads, parses and serves
// every request the buffer holds whole, keeps the connection alive for the next
// one and gives the descriptor back when the client, the request or the server
// ends it.
//
// The loop owns its buffers, so a connection allocates once and reuses the same
// bytes for every request it serves. A request the parser refuses is answered with
// the status its reason names and the connection closes, because the framing is
// no longer known.
fn serve_conn(app &vix.App, conn &net.TcpConn, opts Options, limits vix.Limits, s &Server) {
	slot := s.register(conn) or {
		mut out := []u8{cap: opts.write_buffer}
		write_error(mut out, conn, vix.fail(
			status:  503
			code:    'too_many_connections'
			message: 'the server is at its connection limit'
		))
		conn.close() or {}
		return
	}
	defer {
		s.unregister(slot)
		conn.close() or {}
	}
	mut st := &ConnState{}
	st.raw.remote_addr = peer_addr(conn)
	mut read := []u8{len: opts.read_buffer}
	mut out := []u8{cap: opts.write_buffer}
	mut filled := 0
	mut scan := new_head_scan()
	mut chunk := Chunked{}
	mut chunk_ready := false
	mut head_done := false
	mut ctx := vix.Ctx{}
	mut scratch := kit.new_worker()
	for {
		// Serve every request the buffer holds whole. The scan resumes where it
		// stopped, so a request split across two reads is scanned once.
		for {
			code := scan.feed(read[..filled], mut st.raw, limits)
			if code < 0 {
				write_error(mut out, conn, head_failure(code, limits))
				return
			}
			if code != head_complete {
				break
			}
			head_done = true
			mut body_end := scan.body_at
			mut consumed := scan.body_at
			if scan.chunked {
				if !chunk_ready {
					chunk = new_chunked(scan.body_at)
					chunk_ready = true
				}
				chunk = chunk_feed(chunk, read[..filled], limits) or {
					write_error(mut out, conn, chunk_failure(err))
					return
				}
				if chunk.stage != .done {
					break
				}
				body_end = chunk.write
				// The trailers belong to no handler, but they are bytes of this
				// request: the next one starts after them.
				consumed = chunk.read
			} else if scan.length > 0 {
				if i64(filled - scan.body_at) < scan.length {
					break
				}
				body_end = scan.body_at + int(scan.length)
				consumed = body_end
			}
			// The body is a view of the read buffer, so the slice is not cloned
			// into the source: the request owns no bytes of its own.
			st.raw.source = vix.Buffered{
				data: unsafe { read[scan.body_at..body_end] }
			}
			// The request is in flight from here to the last byte of its response,
			// so a shutdown leaves this connection alone until then.
			stdatomic.store_u64(&slot.busy, 1)
			scratch.seed(mut ctx)
			app.serve_into(mut ctx, &st.raw)
			scratch.store(&ctx)
			if ctx.resp.takeover_mode() != .none {
				// A handler that took the connection writes its own bytes, so this
				// loop writes none and the descriptor ends here.
				return
			}
			// The client is told the connection ends here, so a proxy in front of it
			// does not keep a socket the transport is about to close.
			close_after := scan.close
			if close_after && !kit.has_header(ctx.resp.headers, 'connection') {
				ctx.resp.headers << 'Connection: close\r\n'.bytes()
			}
			out.clear()
			match ctx.resp.body {
				vix.Text {
					kit.write_response(mut out, &ctx, st.raw.method)
				}
				else {
					write_error(mut out, conn, vix.fail(
						status:  500
						code:    'unsupported_body'
						message: 'this transport does not send file and stream bodies yet'
					))
					return
				}
			}
			conn.write(out) or {
				stdatomic.store_u64(&slot.busy, 0)
				return
			}
			stdatomic.store_u64(&slot.busy, 0)
			// The next request starts where this one ended, so the bytes it left
			// move to the front and the parser starts over on them.
			remaining := filled - consumed
			if remaining > 0 {
				unsafe { vmemmove(&read[0], &read[consumed], remaining) }
			}
			filled = remaining
			scan = new_head_scan()
			chunk = Chunked{}
			chunk_ready = false
			head_done = false
			if close_after || stdatomic.load_u64(&slot.closing) != 0 {
				return
			}
		}
		if filled == read.len && !ensure_room(mut read, limits) {
			err := if head_done {
				vix.fail(
					status:  413
					code:    'payload_too_large'
					message: 'the request body is larger than ${limits.max_body_size} bytes'
				)
			} else {
				vix.fail(
					status:  431
					code:    'headers_too_large'
					message: 'the request head is larger than ${limits.max_header_size} bytes'
				)
			}
			write_error(mut out, conn, err)
			return
		}
		// A connection that has sent nothing is idle; one in the middle of a
		// request is bounded by the shorter header timeout.
		conn.set_read_timeout(if filled == 0 { opts.idle_timeout } else { opts.header_timeout })
		n := conn.read(mut read[filled..]) or { return }
		if n == 0 {
			return
		}
		filled += n
	}
}

// ensure_room doubles the read buffer so the next read has room, up to the head
// and body ceilings the limits set. A buffer that already reaches them cannot grow
// and the caller answers the request with the status its stage names.
fn ensure_room(mut read []u8, limits vix.Limits) bool {
	ceiling := int(limits.max_header_size) + int(limits.max_body_size) + 2
	if read.len >= ceiling {
		return false
	}
	mut next := read.len * 2
	if next > ceiling {
		next = ceiling
	}
	read.grow_cap(next)
	unsafe {
		read.len = next
	}
	return true
}

// write_error answers a request with the status and message of `err` and closes
// the connection, which is what a refused request does.
fn write_error(mut out []u8, conn &net.TcpConn, err vix.HttpError) {
	out.clear()
	kit.write_head(mut out, kit.Head{
		status: err.status
		length: i64(err.message.len)
		close:  true
	})
	out << err.message.bytes()
	conn.write(out) or {}
}

// peer_addr returns the address the connection was accepted from, as a bare IP
// literal: the core compares it against `Options.trusted_proxy`. It runs once per
// connection, so `Request.client_ip` costs no syscall per request.
//
// `net` renders the address with its port, so the port is cut off here and not in
// the core, which never imports `net`. The zone of a link-local address goes with
// it: a proxy is named by a routable address.
fn peer_addr(conn &net.TcpConn) string {
	addr := conn.peer_addr() or { return '' }
	rendered := addr.str()
	if rendered.starts_with('[') {
		end := rendered.index_u8(`]`)
		if end < 0 {
			return ''
		}
		bracketed := rendered[1..end]
		zone := bracketed.index_u8(`%`)
		return if zone > 0 { bracketed[..zone] } else { bracketed }
	}
	colon := rendered.last_index_u8(`:`)
	if colon < 0 {
		return ''
	}
	return rendered[..colon]
}
