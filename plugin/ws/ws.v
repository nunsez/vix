module ws

import crypto.sha1
import encoding.base64
import strings
import sync
import sync.stdatomic
import time
import vix
import vix.hub
import vix.internal.heap as vheap

// WsReleaser matches a connection that owns a heap handle and releases it after
// a failed attach has closed the descriptor.
interface WsReleaser {
mut:
	release()
}

// ws_guid is the constant of RFC 6455 that makes the accept key a proof that the
// server understood the handshake and not a replay of the client's key.
const ws_guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

// ws_default_max_message is the message limit of a handler that does not set one.
const ws_default_max_message = 16384

// ws_max_close_reason is the room a close frame leaves for the reason: a control
// frame carries at most 125 bytes and the code takes two.
const ws_max_close_reason = 123

// ws_held_max is how many bytes of partially assembled messages one route's loop
// may hold at once. A connection has its own `max_message`, but many connections
// together could otherwise pin an unbounded amount of memory on a loop.
const ws_held_max = 64 * 1024 * 1024

// WsMessage is one complete message the client sent. `data` borrows the decoder's
// buffer and is valid only for the callback, so a handler that keeps it must copy
// it. A fragmented message arrives once, with the fragments already joined.
pub struct WsMessage {
pub:
	// text is true for a text message and false for a binary one.
	text bool
	// data is the message payload.
	data []u8
}

// WsRequest is the handshake request the connection was opened with. It is empty
// unless `WsHandler.capture_request` is true; when captured, the plugin copies it
// before the connection is detached, because the request belongs to the adapter
// and is reused as soon as the handler returns, and a callback may read it for
// the life of the connection.
pub struct WsRequest {
pub:
	// path is the request path, without the query.
	path string
	// query is the raw query string, without the leading `?`.
	query string
	// headers is the request header list.
	headers []vix.HeaderKV
	// protocol is the subprotocol the server selected, or `''` when it selected
	// none.
	protocol string
}

// header returns the value of a handshake header by name, case-insensitively, or
// `''` when the header is absent. A repeated header yields the first value.
pub fn (r &WsRequest) header(name string) string {
	for h in r.headers {
		if strings.equal_fold(h.key, name) {
			return h.value
		}
	}
	return ''
}

// WsHandler is what a route hands `ws.new`. Every field is optional and the type
// is `@[params]`, so a route sets only the callbacks it means:
//
//	r.get('/ws', ws.new(on_message: fn (mut w ws.Ws, msg ws.WsMessage) {
//		w.write_text_bytes(msg.data) or {}
//	}))!
//
// Every callback runs on the hub's loop thread and must not block: a callback that
// waits holds every connection on that loop (D137).
@[params]
pub struct WsHandler {
pub:
	// on_open runs once after the handshake, before the loop watches the socket.
	on_open fn (mut ws Ws) = unsafe { nil }
	// on_message runs for every complete message, with the fragments joined.
	on_message fn (mut ws Ws, msg WsMessage) = unsafe { nil }
	// on_close runs once when the connection ends, whatever ended it. `Ws` carries
	// the close code and reason at that point.
	on_close fn (mut ws Ws) = unsafe { nil }
	// max_message is the largest message the plugin reassembles. A larger one
	// closes the connection with 1009. Zero means the default.
	max_message int = ws_default_max_message
	// idle_timeout closes a connection that carried no traffic in either direction
	// for this long with 1001. Zero disables the check.
	idle_timeout time.Duration
	// protocols are the subprotocols the server accepts. When the list is not
	// empty, one of the client's offers must match it or the handshake is 400.
	protocols []string
	// check_origin decides whether an `Origin` header is allowed. A nil function
	// accepts every origin. A refusal is 403.
	check_origin fn (origin string) bool = unsafe { nil }
	// capture_request copies the handshake request into `Ws.request`. The default
	// is false: the snapshot allocates strings and a header list that most
	// handlers never read, and the handshake path keeps only the protocol when
	// it is needed. Set it to true when a callback reads `Ws.request`.
	capture_request bool
}

// WsBudget is the shared fragment budget of one route on one loop.
struct WsBudget {
mut:
	held u64
}

// acquire reserves `n` bytes and returns false when the budget would be exceeded.
fn (mut b WsBudget) acquire(n int) bool {
	if n <= 0 {
		return true
	}
	now := stdatomic.add_u64(&b.held, n)
	if now > u64(ws_held_max) {
		stdatomic.sub_u64(&b.held, n)
		return false
	}
	return true
}

// release returns `n` bytes to the budget.
fn (mut b WsBudget) release(n int) {
	if n <= 0 {
		return
	}
	stdatomic.sub_u64(&b.held, n)
}

// Ws is one WebSocket connection. A callback receives it and writes through it
// on the connection's loop thread; the bytes go through the hub's loop-owned
// output queue and are flushed before the callback returns. For a send from
// another thread use `ws.broadcast` or the hub client's thread-safe write.
pub struct Ws {
pub mut:
	// client is the hub connection the plugin attached. It is set before
	// `on_open` runs and is never nil inside a callback.
	client &hub.Client = unsafe { nil }
	// close_code is the close code of the connection: the one the peer sent, the
	// one the plugin sent, 1005 when the peer sent a close frame without a code,
	// or 1006 when the connection ended without a close frame. It is set before
	// `on_close` runs.
	close_code int
	// close_reason is the reason that came with `close_code`.
	close_reason string
pub:
	// request is the handshake request of the connection. It is empty unless
	// `WsHandler.capture_request` is true.
	request WsRequest
mut:
	handler     WsHandler
	decoder     FrameDecoder
	pending     []u8
	out_limit   int
	last_active i64
	closed      bool
	released    bool
	// close_reason_storage owns the close reason bytes independently of the
	// public `close_reason` field, so a handler that overwrites the field cannot
	// free a literal or leak the allocation.
	close_reason_storage string
	budget               &WsBudget     = unsafe { nil }
	owner                &WsShardQueue = unsafe { nil }
	fragment_held        int
	// attaching is true while `hub.attach` runs; `close_called` records that
	// `on_close` already ran. Together they let a failed attach free the object
	// once instead of leaking it or reading a freed pointer.
	attaching    bool
	close_called bool
}

// write_text sends one text message.
pub fn (mut ws Ws) write_text(s string) ! {
	payload := if s == '' { []u8{} } else { unsafe { s.str.vbytes(s.len) } }
	ws.write_frame(op_text, payload)!
}

// write_text_bytes sends one text message from bytes the caller already has. The
// bytes are copied into the connection's output queue, so the caller keeps
// ownership and may reuse them after the call.
pub fn (mut ws Ws) write_text_bytes(data []u8) ! {
	ws.write_frame(op_text, data)!
}

// write_binary sends one binary message.
pub fn (mut ws Ws) write_binary(data []u8) ! {
	ws.write_frame(op_binary, data)!
}

// close sends a close frame with `code` and `reason` and then closes the
// connection. The hub flushes the frame before it shuts the writing side down, so
// the peer sees the code. The reason is cut to the 123 bytes a control frame
// leaves, on a UTF-8 boundary. An invalid code is an error and closes nothing.
pub fn (mut ws Ws) close(code int, reason string) ! {
	if ws.closed {
		return
	}
	if !close_code_valid(code) {
		return error('ws: ${code} is not a valid close code')
	}
	ws.send_close(code, reason)
	if !isnil(ws.client) {
		ws.client.close_loop()
	}
}

// write_frame builds the frame header on the stack and appends it with the
// payload in one queued write, so no intermediate frame buffer is allocated or
// copied. A message that does not fit the hub's output limit is an error and
// leaves the connection open: one oversized message is not a slow peer, and
// closing for it would turn a caller's mistake into a dead connection.
fn (mut ws Ws) write_frame(opcode u8, payload []u8) ! {
	if ws.closed {
		return error('ws: the connection is closed')
	}
	if isnil(ws.client) {
		return error('ws: the connection is not attached')
	}
	mut head := [10]u8{}
	hlen := frame_head(mut head, opcode, payload.len)
	limit := ws.out_limit
	if limit > 0 && hlen + payload.len > limit {
		return error('ws: a message of ${hlen + payload.len} bytes exceeds the hub output limit of ${limit} bytes')
	}
	ws.client.write_loop_parts(head[..hlen], payload)!
	if ws.handler.idle_timeout > 0 {
		ws.last_active = time.sys_mono_now()
	}
}

// send_close writes a close frame and marks the connection closed without
// starting the handshake: the caller either closes the connection itself or the
// hub does.
fn (mut ws Ws) send_close(code int, reason string) {
	ws.send_close_parts(code, reason, false)
}

// send_close_parts is send_close with ownership of `reason`: the peer's close
// reason is copied by the plugin and released with the connection, while a
// reason passed by the application stays the caller's.
fn (mut ws Ws) send_close_parts(code int, reason string, owned bool) {
	// The public `close_reason` is writable by a handler, so ownership lives in
	// `close_reason_storage`; an application-supplied reason is copied before the
	// previous storage is released, which also keeps `ws.close(code, ws.close_reason)`
	// from freeing the string it is about to reuse.
	new_storage := if reason == '' {
		''
	} else if owned {
		reason
	} else {
		reason.clone()
	}
	if ws.close_reason_storage != '' {
		vheap.release_string(ws.close_reason_storage)
	}
	ws.close_reason_storage = new_storage
	ws.closed = true
	ws.close_code = code
	ws.close_reason = new_storage
	if isnil(ws.client) {
		return
	}
	reason_bytes := if reason == '' { []u8{} } else { unsafe { reason.str.vbytes(reason.len) } }
	truncated := truncate_utf8(reason_bytes, ws_max_close_reason)
	mut payload := [125]u8{}
	payload[0] = u8((code >> 8) & 0xff)
	payload[1] = u8(code & 0xff)
	for i in 0 .. truncated.len {
		payload[2 + i] = truncated[i]
	}
	mut head := [10]u8{}
	hlen := frame_head(mut head, op_close, 2 + truncated.len)
	ws.client.write_loop_parts(head[..hlen], payload[..2 + truncated.len]) or {}
}

// send_close_empty answers a peer that sent a close frame without a code. RFC 6455
// has no code for that case (1005 is reserved for the local API), so the reply
// carries no payload either and the code stays 1005.
fn (mut ws Ws) send_close_empty() {
	if ws.close_reason_storage != '' {
		vheap.release_string(ws.close_reason_storage)
		ws.close_reason_storage = ''
	}
	ws.closed = true
	ws.close_code = 1005
	ws.close_reason = ''
	if isnil(ws.client) {
		return
	}
	mut head := [10]u8{}
	hlen := frame_head(mut head, op_close, 0)
	ws.client.write_loop_parts(head[..hlen], []u8{}) or {}
}

// shutdown writes the close frame a hub shutdown needs, so the peer sees 1001 and
// not a bare TCP FIN. The hub closes the connection afterwards.
fn (mut ws Ws) shutdown() {
	if ws.closed {
		return
	}
	ws.send_close(1001, 'going away')
}

// feed appends the bytes the loop read and decodes as many complete frames as
// they hold. The incomplete tail is kept for the next read, so a frame that
// straddles two reads is reassembled and not lost.
// sync_fragment_budget keeps the loop's held-fragment charge equal to the
// decoder's fragment buffer. It returns false when the budget refused the growth;
// in that case the connection is already closing with 1013.
fn (mut ws Ws) sync_fragment_budget() bool {
	if isnil(ws.budget) {
		return true
	}
	cur := ws.decoder.fragment.len
	if cur > ws.fragment_held {
		if !ws.budget.acquire(cur - ws.fragment_held) {
			ws.release_fragment_budget()
			ws.close(1013, 'fragment budget exceeded') or {}
			return false
		}
		ws.fragment_held = cur
	} else if cur < ws.fragment_held {
		ws.budget.release(ws.fragment_held - cur)
		ws.fragment_held = cur
	}
	return true
}

// release_fragment_budget returns this connection's held fragment bytes to the
// route's loop budget.
fn (mut ws Ws) release_fragment_budget() {
	if ws.fragment_held > 0 && !isnil(ws.budget) {
		ws.budget.release(ws.fragment_held)
	}
	ws.fragment_held = 0
}

fn (mut ws Ws) feed(data []u8) {
	if ws.closed {
		return
	}
	if ws.handler.idle_timeout > 0 {
		ws.last_active = time.sys_mono_now()
	}
	if ws.pending.len > 0 {
		vheap.grow(mut ws.pending, ws.pending.len + data.len)
		ws.pending << data
		// The decoder and its callbacks slice this view, not `ws.pending` itself. An
		// unmanaged view does not mark the managed buffer as shared, so `delete_many`
		// below shifts the tail in place and keeps the capacity for the next read.
		buf := unsafe { ws.pending.data.vbytes(ws.pending.len) }
		mut consumed := 0
		for consumed < buf.len {
			mut rest := unsafe { buf[consumed..] }
			frame := ws.decoder.decode(mut rest)
			if (ws.fragment_held > 0 || ws.decoder.fragment.len > 0)
				&& !ws.sync_fragment_budget() {
				return
			}
			if frame.kind == .need_more {
				if frame.consumed == 0 {
					break
				}
				consumed += frame.consumed
				continue
			}
			if !ws.apply_frame(frame) {
				return
			}
			consumed += frame.consumed
			if ws.closed {
				break
			}
		}
		if consumed > 0 {
			// The bytes were consumed from the front, so the tail moves down in place
			// and the backing array is reused instead of copied.
			ws.pending.delete_many(0, consumed)
		}
		return
	}
	// The common case has no partial frame: decode the read buffer in place and
	// keep only an incomplete tail. This avoids copying every complete frame into
	// `pending` just to consume it again.
	mut consumed := 0
	for consumed < data.len {
		mut rest := unsafe { data[consumed..] }
		frame := ws.decoder.decode(mut rest)
		if (ws.fragment_held > 0 || ws.decoder.fragment.len > 0)
			&& !ws.sync_fragment_budget() {
			return
		}
		if frame.kind == .need_more {
			if frame.consumed == 0 {
				break
			}
			consumed += frame.consumed
			continue
		}
		if !ws.apply_frame(frame) {
			return
		}
		consumed += frame.consumed
		if ws.closed {
			break
		}
	}
	if !ws.closed && consumed < data.len {
		tail := unsafe { data[consumed..] }
		vheap.grow(mut ws.pending, ws.pending.len + tail.len)
		ws.pending << tail
	}
}

// apply_frame delivers one decoded frame or closes the connection on a protocol
// failure. It returns false when the failure already ended the connection.
fn (mut ws Ws) apply_frame(frame DecodedFrame) bool {
	if frame.kind == .failure {
		ws.close(frame.close_code, frame.reason) or {}
		return false
	}
	if frame.kind == .message {
		ws.deliver(WsMessage{
			text: frame.opcode == op_text
			data: frame.payload
		})
	} else {
		ws.control(frame)
	}
	return true
}

// control answers a ping, ignores a pong and answers a close before closing.
fn (mut ws Ws) control(frame DecodedFrame) {
	match frame.opcode {
		op_ping {
			ws.write_frame(op_pong, frame.payload) or {}
		}
		op_close {
			if frame.payload.len == 0 {
				ws.send_close_empty()
			} else {
				code := (int(frame.payload[0]) << 8) | int(frame.payload[1])
				ws.send_close_parts(code, frame.payload[2..].bytestr(), true)
			}
			if !isnil(ws.client) {
				ws.client.close_loop()
			}
		}
		else {}
	}
}

fn (mut ws Ws) deliver(msg WsMessage) {
	if !isnil(ws.handler.on_message) {
		ws.handler.on_message(mut ws, msg)
	}
}

fn (mut ws Ws) opened() {
	if !isnil(ws.handler.on_open) {
		ws.handler.on_open(mut ws)
	}
}

fn (mut ws Ws) finished() {
	ws.closed = true
	if ws.close_code == 0 {
		// No close frame: the peer dropped the connection.
		ws.close_code = 1006
	}
	if !isnil(ws.handler.on_close) {
		ws.handler.on_close(mut ws)
	}
}

// release_buffers frees the per-connection state after `on_close` has run. A GC
// build leaves the blocks to the collector; a no-GC build returns them, so a
// server that churns connections keeps a flat RSS.
fn (mut ws Ws) release_buffers() {
	if ws.released {
		return
	}
	ws.released = true
	ws.release_fragment_budget()
	ws.client = unsafe { nil }
	vheap.release(ws.pending)
	ws.pending = []u8{}
	vheap.release(ws.decoder.fragment)
	ws.decoder = FrameDecoder{}
	if ws.close_reason_storage != '' {
		vheap.release_string(ws.close_reason_storage)
		ws.close_reason_storage = ''
	}
	ws.close_reason = ''
	vheap.release_string(ws.request.path)
	vheap.release_string(ws.request.query)
	vheap.release_string(ws.request.protocol)
	for header in ws.request.headers {
		vheap.release_string(header.key)
		vheap.release_string(header.value)
	}
	vheap.release(ws.request.headers)
	unsafe {
		ws.request = WsRequest{}
	}
	ws.handler = WsHandler{}
	ws.budget = unsafe { nil }
}

// ws_free_max bounds the per-loop reuse list of WebSocket objects, so a burst
// of short connections does not pin every `Ws` object for the process lifetime.
const ws_free_max = 4096

fn (mut ws Ws) free_self() {
	ws.release_buffers()
	mut owner := ws.owner
	ws.owner = unsafe { nil }
	if !isnil(owner) {
		if owner.free.len < ws_free_max {
			vheap.grow(mut owner.free, owner.free.len + 1)
			owner.free << unsafe { &Ws(ws) }
		} else {
			vheap.release_ptr(&ws)
		}
		return
	}
	vheap.release_ptr(&ws)
}

fn (mut ws Ws) tick() {
	idle := ws.handler.idle_timeout
	if idle <= 0 || ws.closed {
		return
	}
	if time.sys_mono_now() - ws.last_active >= i64(idle) {
		ws.close(1001, 'idle') or {}
	}
}

// truncate_utf8 cuts `bytes` to at most `limit` bytes without splitting a rune.
fn truncate_utf8(bytes []u8, limit int) []u8 {
	if bytes.len <= limit {
		return bytes
	}
	mut n := limit
	for n > 0 && bytes[n] & 0xc0 == 0x80 {
		n--
	}
	return bytes[..n]
}

// Handshake is the outcome of validating the upgrade request. A failure carries
// the status the handler answers with, so the caller writes one response and not
// an error branch per rule.
struct Handshake {
	ok         bool
	status     int
	message    string
	accept     [28]u8
	accept_len int
	protocol   string
}

fn hs_fail(status int, message string) Handshake {
	return Handshake{
		status:  status
		message: message
	}
}

// token_list_has reports whether a comma-separated header value carries `token`,
// ASCII case-insensitively. `Connection: keep-alive, Upgrade` is one such list.
fn token_list_has(value []u8, token string) bool {
	mut i := 0
	for i < value.len {
		for i < value.len && (value[i] == ` ` || value[i] == `\t` || value[i] == `\r`
			|| value[i] == `\n`) {
			i++
		}
		start := i
		for i < value.len && value[i] != `,` {
			i++
		}
		mut end := i
		for end > start && (value[end - 1] == ` ` || value[end - 1] == `\t`
			|| value[end - 1] == `\r` || value[end - 1] == `\n`) {
			end--
		}
		if end - start == token.len {
			mut same := true
			for j in 0 .. token.len {
				mut a := value[start + j]
				mut b := token[j]
				if a >= `A` && a <= `Z` {
					a += 32
				}
				if b >= `A` && b <= `Z` {
					b += 32
				}
				if a != b {
					same = false
					break
				}
			}
			if same {
				return true
			}
		}
		if i < value.len {
			i++
		}
	}
	return false
}

// ws_b64_value returns the value of a standard base64 symbol, or -1 for any
// other byte.
fn ws_b64_value(c u8) int {
	return match c {
		`A`...`Z` { int(c - `A`) }
		`a`...`z` { int(c - `a`) + 26 }
		`0`...`9` { int(c - `0`) + 52 }
		`+` { 62 }
		`/` { 63 }
		else { -1 }
	}
}

// find_ws_protocol returns the first offered subprotocol that is in `protocols`,
// without splitting the header or copying a candidate.
fn find_ws_protocol(raw []u8, protocols []string) string {
	mut i := 0
	for i <= raw.len {
		mut start := i
		for start < raw.len && (raw[start] == ` ` || raw[start] == `\t`
			|| raw[start] == `\r` || raw[start] == `\n` || raw[start] == `\v`
			|| raw[start] == `\f`) {
			start++
		}
		mut end := i
		for end < raw.len && raw[end] != `,` {
			end++
		}
		mut stop := end
		for stop > start && (raw[stop - 1] == ` ` || raw[stop - 1] == `\t`
			|| raw[stop - 1] == `\r` || raw[stop - 1] == `\n`
			|| raw[stop - 1] == `\v` || raw[stop - 1] == `\f`) {
			stop--
		}
		for p in protocols {
			if p.len == stop - start {
				mut same := true
				for j in 0 .. p.len {
					if raw[start + j] != p[j] {
						same = false
						break
					}
				}
				if same {
					return p
				}
			}
		}
		if end >= raw.len {
			break
		}
		i = end + 1
	}
	return ''
}

// validate_ws_key checks that `key` is the canonical base64 encoding of 16
// bytes. It accepts exactly the keys `base64.decode_strict` accepted for a
// 16-byte result, without allocating or decoding a buffer nobody reads.
fn validate_ws_key(key []u8) bool {
	if key.len != 24 || key[22] != `=` || key[23] != `=` {
		return false
	}
	for si := 0; si < 20; si += 4 {
		if ws_b64_value(key[si]) < 0 || ws_b64_value(key[si + 1]) < 0
			|| ws_b64_value(key[si + 2]) < 0 || ws_b64_value(key[si + 3]) < 0 {
			return false
		}
	}
	v0 := ws_b64_value(key[20])
	v1 := ws_b64_value(key[21])
	return v0 >= 0 && v1 >= 0 && v1 & 0x0f == 0
}

// handshake_accept computes the `Sec-WebSocket-Accept` value without allocating
// the accept string: the digest is finalized into a stack array and encoded into
// a stack buffer.
fn handshake_accept(key []u8) ?[28]u8 {
	mut digest := sha1.new()
	digest.write(key) or {
		unsafe { digest.free() }
		vheap.release_ptr(digest)
		return none
	}
	guid := unsafe { ws_guid.str.vbytes(ws_guid.len) }
	digest.write(guid) or {
		unsafe { digest.free() }
		vheap.release_ptr(digest)
		return none
	}
	mut sum := [20]u8{}
	mut sum_view := unsafe { (&sum[0]).vbytes(20) }
	digest.checksum_into(mut sum_view)
	unsafe { digest.free() }
	vheap.release_ptr(digest)
	mut accept := [28]u8{}
	base64.encode_in_buffer(sum_view, &accept[0])
	return accept
}

// check_handshake validates the upgrade request and computes the accept key. It
// writes nothing, so the caller decides the status of a refusal.
fn check_handshake(mut req vix.Request, handler &WsHandler) Handshake {
	if req.method() != .get {
		return hs_fail(400, 'the WebSocket handshake must be a GET')
	}
	if req.raw_header('host').len == 0 {
		return hs_fail(400, 'missing Host')
	}
	if !token_list_has(req.raw_header('upgrade'), 'websocket') {
		return hs_fail(400, 'missing Upgrade: websocket')
	}
	if !token_list_has(req.raw_header('connection'), 'upgrade') {
		return hs_fail(400, 'missing Connection: Upgrade')
	}
	if !token_list_has(req.raw_header('sec-websocket-version'), '13') {
		return hs_fail(426, 'unsupported WebSocket version')
	}
	key := req.raw_header('sec-websocket-key')
	if key.len == 0 {
		return hs_fail(400, 'missing Sec-WebSocket-Key')
	}
	if !validate_ws_key(key) {
		return hs_fail(400, 'invalid Sec-WebSocket-Key')
	}
	if !isnil(handler.check_origin) {
		if !handler.check_origin(req.raw_header('origin').bytestr()) {
			return hs_fail(403, 'origin refused')
		}
	}
	mut protocol := ''
	if handler.protocols.len > 0 {
		raw_protocol := req.raw_header('sec-websocket-protocol')
		if raw_protocol.len > 0 {
			protocol = find_ws_protocol(raw_protocol, handler.protocols)
		}
		if protocol == '' {
			return hs_fail(400, 'no supported Sec-WebSocket-Protocol')
		}
	}
	accept := handshake_accept(key) or {
		return hs_fail(400, 'invalid Sec-WebSocket-Key')
	}
	return Handshake{
		ok:         true
		accept:     accept
		accept_len: 28
		protocol:   protocol
	}
}

// put_head_bytes appends `bytes` to a stack handshake head at `n` and returns
// the new length, or -1 when the head would not fit.
fn put_head_bytes(mut head [256]u8, n int, bytes []u8) int {
	if n + bytes.len > head.len {
		return -1
	}
	if bytes.len == 0 {
		return n
	}
	unsafe {
		vmemcpy(&u8(&head[n]), bytes.data, bytes.len)
	}
	return n + bytes.len
}

// put_head_str appends the bytes of `s` to a stack handshake head at `n` and
// returns the new length, or -1 when the head would not fit.
fn put_head_str(mut head [256]u8, n int, s string) int {
	return put_head_bytes(mut head, n, unsafe { s.str.vbytes(s.len) })
}

// handshake_head_into builds the `101` response in `head` and returns its length,
// or -1 when a configured protocol does not fit. It is the plugin's head and not
// the adapter's: the transport writes no response for a detached connection
// (D133, D143).
fn handshake_head_into(mut head [256]u8, hs &Handshake) int {
	mut n := put_head_str(mut head, 0, 'HTTP/1.1 101 Switching Protocols\r\n')
	if n < 0 {
		return -1
	}
	n = put_head_str(mut head, n, 'Upgrade: websocket\r\n')
	if n < 0 {
		return -1
	}
	n = put_head_str(mut head, n, 'Connection: Upgrade\r\n')
	if n < 0 {
		return -1
	}
	n = put_head_str(mut head, n, 'Sec-WebSocket-Accept: ')
	if n < 0 {
		return -1
	}
	n = put_head_bytes(mut head, n, unsafe { (&hs.accept[0]).vbytes(hs.accept_len) })
	if n < 0 {
		return -1
	}
	n = put_head_str(mut head, n, '\r\n')
	if n < 0 {
		return -1
	}
	if hs.protocol != '' {
		n = put_head_str(mut head, n, 'Sec-WebSocket-Protocol: ')
		if n < 0 {
			return -1
		}
		n = put_head_str(mut head, n, hs.protocol)
		if n < 0 {
			return -1
		}
		n = put_head_str(mut head, n, '\r\n')
		if n < 0 {
			return -1
		}
	}
	n = put_head_str(mut head, n, '\r\n')
	if n < 0 {
		return -1
	}
	return n
}

// handshake_head_alloc is the fallback for a protocol string too long for the
// stack head.
fn handshake_head_alloc(hs &Handshake) []u8 {
	mut head := []u8{cap: 160 + hs.protocol.len}
	head << 'HTTP/1.1 101 Switching Protocols\r\n'.bytes()
	head << 'Upgrade: websocket\r\n'.bytes()
	head << 'Connection: Upgrade\r\n'.bytes()
	head << 'Sec-WebSocket-Accept: '.bytes()
	head << unsafe { (&hs.accept[0]).vbytes(hs.accept_len) }
	head << '\r\n'.bytes()
	if hs.protocol != '' {
		head << 'Sec-WebSocket-Protocol: '.bytes()
		head << hs.protocol.bytes()
		head << '\r\n'.bytes()
	}
	head << '\r\n'.bytes()
	return head
}

// tick_for turns an idle timeout into the hub's timer interval. Half the timeout
// means the close happens within one timeout of the last traffic, not two.
fn tick_for(idle time.Duration) time.Duration {
	if idle <= 0 {
		return 0
	}
	half := idle / 2
	if half <= 0 {
		return idle
	}
	return half
}

// new returns the route handler that upgrades a request and keeps the connection
// on the event loop of the transport that served the upgrade. With `http1` and
// `App.hub` that loop is one of the application's hub workers, so HTTP requests
// and WebSockets share the same workers and `broadcast` reaches every one of
// them. A transport with no event loop of its own has no serving loop and must
// use `new_on`.
//
// A request that fails the handshake gets a plain HTTP response (400, 403 or 426)
// and no connection is taken. A successful one writes the `101` through the
// detached connection, so the adapter sends nothing and does not close it, and
// the hub owns the socket from then on.
pub fn new(handler WsHandler) vix.Handler {
	return new_route(handler, unsafe { &hub.Pool(nil) }, true)
}

// new_on returns the route handler that upgrades a request and attaches the
// connection to `loop`, a pool the application owns. Use it when the connection
// must attach to an explicit pool; with `http1` prefer `new`, which keeps the
// connection on the worker that served the upgrade.
pub fn new_on(loop &hub.Pool, handler WsHandler) vix.Handler {
	return new_route(handler, loop, false)
}

fn new_route(handler WsHandler, loop &hub.Pool, use_serving_loop bool) vix.Handler {
	// One dispatcher per route, not one closure per connection: the closure
	// runtime retains every closure created until it is explicitly released, and
	// a server that accepts connections for hours must not grow with them.
	// The queue and its per-loop wake closures live on the ordinary heap: the
	// queue outlives route registration, and the GC must see the queued
	// connections and the `Ws` objects through it.
	mut queue := &WsAttachQueue{}
	route := fn [loop, handler, queue, use_serving_loop] (mut c vix.Ctx) ! {
		hs := check_handshake(mut c.req, handler)
		if !hs.ok {
			c.resp.status(hs.status)
			if hs.status == 426 {
				c.resp.set_header(.sec_websocket_version, '13')!
			}
			c.resp.text(hs.message)
			return
		}
		mut conn := c.detach()!
		// The loop owns the connection from here on, and `detach` put this handler
		// on the ordinary heap, so the `Ws` object outlives the request. The request
		// snapshot is opt-in: copying it costs strings and a header list that most
		// handlers never read. `hs.protocol` was negotiated before the detach, so
		// it is still the arena's and is copied when it is captured.
		mut request := if handler.capture_request {
			WsRequest{
				path:     c.req.path().clone()
				query:    c.req.query_string()
				headers:  clone_ws_headers(c.req.headers())
				protocol: if hs.protocol == '' { '' } else { hs.protocol.clone() }
			}
		} else {
			WsRequest{}
		}
		mut head := [256]u8{}
		head_len := handshake_head_into(mut head, &hs)
		if head_len >= 0 {
			conn.write(head[..head_len]) or {
				free_ws_request(mut request)
				conn.close() or {}
				return
			}
		} else {
			head_alloc := handshake_head_alloc(&hs)
			conn.write(head_alloc) or {
				vheap.release(head_alloc)
				free_ws_request(mut request)
				conn.close() or {}
				return
			}
			vheap.release(head_alloc)
		}
		if conn is hub.Conn {
			mut hub_conn := conn as hub.Conn
			if use_serving_loop {
				loop_ptr := c.serving_loop()
				if isnil(loop_ptr) {
					free_ws_request(mut request)
					hub_conn.close() or {}
					return error('ws: the serving transport has no event loop; use ws.new_on')
				}
				mut target := unsafe { &hub.Hub(loop_ptr) }
				// A request task may migrate under an M:N scheduler; enqueue uses
				// Hub.post, which is safe from any thread, instead of post_from_loop.
				queue.enqueue(target, hub_conn, handler, request)
			} else {
				mut pool := unsafe { &hub.Pool(loop) }
				mut target := pool.next_loop()
				queue.enqueue(target, hub_conn, handler, request)
			}
		} else {
			free_ws_request(mut request)
			conn.close() or {}
		}
	}
	return route
}

// clone_ws_headers copies a header list and its strings, so a captured snapshot
// owns its data and never frees a string the request still references.
fn clone_ws_headers(headers []vix.HeaderKV) []vix.HeaderKV {
	mut cloned := []vix.HeaderKV{cap: headers.len}
	for header in headers {
		cloned << vix.HeaderKV{
			key:   header.key.clone()
			value: header.value.clone()
		}
	}
	return cloned
}

// free_ws_request releases a captured snapshot that will never reach a `Ws`.
fn free_ws_request(mut request WsRequest) {
	vheap.release_string(request.path)
	vheap.release_string(request.query)
	vheap.release_string(request.protocol)
	for header in request.headers {
		vheap.release_string(header.key)
		vheap.release_string(header.value)
	}
	vheap.release(request.headers)
	request = WsRequest{}
}

// WsAttach is one connection waiting for the loop to attach it. The loop takes
// or allocates the `Ws` object from its own free list, so a handshake on the
// worker thread allocates no `Ws` object.
struct WsAttach {
	conn    hub.Conn
	handler WsHandler
	request WsRequest
}

// WsAttachQueue hands new connections to the pool's loops without creating a
// closure per connection. The route handler picks the next loop, appends the
// connection to that loop's queue and posts the persistent `wake` closure; the
// loop drains only its own queue on its own thread.
struct WsAttachQueue {
mut:
	lock   sync.Mutex
	shards []&WsShardQueue
}

// WsShardQueue is the attach queue of one loop. It lives on the ordinary heap and
// is created once per loop the route sees.
struct WsShardQueue {
mut:
	loop   &hub.Hub = unsafe { nil }
	lock   sync.Mutex
	items  []WsAttach
	off    int
	wake   fn (mut hub.Hub) = unsafe { nil }
	budget &WsBudget        = unsafe { nil }
	free   []&Ws
}

// shard_queue returns the queue of `loop`, creating it and its wake closure on
// first use.
fn (mut q WsAttachQueue) shard_queue(loop &hub.Hub) &WsShardQueue {
	q.lock.lock()
	defer {
		q.lock.unlock()
	}
	for sq in q.shards {
		if sq.loop == loop {
			return sq
		}
	}
	mut sq := &WsShardQueue{
		loop:   unsafe { loop }
		budget: &WsBudget{}
	}
	sq.wake = fn [sq] (mut h hub.Hub) {
		sq.drain(mut h)
	}
	vheap.grow(mut q.shards, q.shards.len + 1)
	q.shards << sq
	return sq
}

fn (mut q WsAttachQueue) enqueue(loop &hub.Hub, conn hub.Conn, handler WsHandler, request WsRequest) {
	mut sq := q.shard_queue(loop)
	sq.lock.lock()
	vheap.grow(mut sq.items, sq.items.len + 1)
	sq.items << WsAttach{
		conn:    conn
		handler: handler
		request: request
	}
	sq.lock.unlock()
	mut target := unsafe { &hub.Hub(loop) }
	target.post(sq.wake)
}

fn (mut sq WsShardQueue) drain(mut h hub.Hub) {
	for {
		sq.lock.lock()
		if sq.off >= sq.items.len {
			sq.items.clear()
			sq.off = 0
			sq.lock.unlock()
			break
		}
		item := sq.items[sq.off]
		sq.items[sq.off] = WsAttach{
			conn: hub.Conn(unsafe { nil })
		}
		sq.off++
		sq.lock.unlock()
		sq.attach(mut h, item)
	}
}

// attach prepares a reused `Ws` object for `item` on the loop and attaches it.
fn (mut sq WsShardQueue) attach(mut h hub.Hub, item WsAttach) {
	mut w := if sq.free.len > 0 { sq.free.pop() } else { &Ws{} }
	w.client = unsafe { nil }
	w.close_code = 0
	w.close_reason = ''
	if w.close_reason_storage != '' {
		vheap.release_string(w.close_reason_storage)
		w.close_reason_storage = ''
	}
	unsafe {
		w.request = item.request
	}
	w.handler = item.handler
	w.decoder = FrameDecoder{
		max_message: if item.handler.max_message > 0 {
			item.handler.max_message
		} else {
			ws_default_max_message
		}
	}
	w.pending = []u8{}
	w.out_limit = 0
	w.last_active = time.sys_mono_now()
	w.closed = false
	w.released = false
	w.budget = sq.budget
	w.owner = sq
	w.fragment_held = 0
	w.attaching = false
	w.close_called = false
	attach_ws(mut h, item.conn, w)
}

fn ws_on_open(mut cl hub.Client) {
	if isnil(cl.data) {
		return
	}
	mut ws := unsafe { &Ws(cl.data) }
	ws.client = &cl
	ws.out_limit = cl.pending_limit()
	ws.opened()
}

fn ws_on_data(mut cl hub.Client, data []u8) {
	if isnil(cl.data) {
		return
	}
	mut ws := unsafe { &Ws(cl.data) }
	ws.feed(data)
}

fn ws_on_close(mut cl hub.Client) {
	if isnil(cl.data) {
		return
	}
	mut ws := unsafe { &Ws(cl.data) }
	cl.data = unsafe { nil }
	ws.close_called = true
	defer {
		if ws.attaching {
			ws.release_buffers()
		} else {
			ws.free_self()
		}
	}
	ws.finished()
}

fn ws_on_tick(mut cl hub.Client) {
	if isnil(cl.data) {
		return
	}
	mut ws := unsafe { &Ws(cl.data) }
	ws.tick()
}

fn ws_on_shutdown(mut cl hub.Client) {
	if isnil(cl.data) {
		return
	}
	mut ws := unsafe { &Ws(cl.data) }
	ws.shutdown()
}

fn attach_ws(mut h hub.Hub, conn hub.Conn, ws &Ws) {
	mut w := unsafe { &Ws(ws) }
	w.attaching = true
	h.attach(conn, hub.Handler{
		data:        voidptr(w)
		on_open:     ws_on_open
		on_data:     ws_on_data
		on_close:    ws_on_close
		on_tick:     ws_on_tick
		on_shutdown: ws_on_shutdown
		tick:        tick_for(w.handler.idle_timeout)
	}) or {
		eprintln('ws: attach failed: ${err.msg()}')
		mut failed := conn
		failed.close() or { eprintln('ws: close failed: ${err.msg()}') }
		if failed is WsReleaser {
			failed.release()
		}
		w.attaching = false
		w.free_self()
		return
	}
	w.attaching = false
	if w.close_called {
		w.free_self()
	}
}

// broadcast frames `text` once and publishes it to `topic`, so every connection
// subscribed to the topic receives one WebSocket text message.
//
// It exists because the hub is byte-oriented: `Hub.publish` fans out the bytes it
// is given without passing them through this plugin, so a subscriber of a topic
// would receive a payload and not a message. Framing here rather than per
// connection also keeps a room of a thousand subscribers at one frame and one
// copy per subscriber. Safe from any thread, like the publish it wraps.
//
//	ws.broadcast(loop, 'room', '{"event":"msg"}')
pub fn broadcast(loop &hub.Pool, topic string, text string) {
	loop.publish(topic, frame_bytes(op_text, text.bytes()))
}
