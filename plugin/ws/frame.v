module ws

import encoding.utf8

// Opcodes of RFC 6455. The plugin writes a whole message and never a
// continuation, so only the five below appear on the wire it produces.
const op_continuation = u8(0)
const op_text = u8(1)
const op_binary = u8(2)
const op_close = u8(8)
const op_ping = u8(9)
const op_pong = u8(10)

// FrameKind is what one call to `FrameDecoder.decode` produced.
enum FrameKind {
	need_more
	message
	control
	failure
}

// DecodedFrame is one frame or the state of the decoder. `payload` borrows the
// input buffer (or the decoder's fragment buffer) and is valid only until the
// next `decode` call, which is why `on_message` gets a whole message and not a
// frame.
struct DecodedFrame {
	kind       FrameKind
	consumed   int
	opcode     u8
	payload    []u8
	close_code int
	reason     string
}

// Utf8State is the unfinished rune of a fragmented text message. Checking each
// fragment against it is what lets a message be validated before it is joined.
struct Utf8State {
mut:
	remaining int
	lower     u8 = 0x80
	upper     u8 = 0xbf
}

// accept checks the bytes of one fragment and keeps the unfinished rune state.
fn (mut state Utf8State) accept(bytes []u8) bool {
	// Index the slice instead of `for byte in bytes`: the latter compiles to a
	// bounds-checked `array_get` call per byte, while `bytes[i]` is a direct load
	// under `-prod`. This runs on every text payload, so the difference is real.
	for i in 0 .. bytes.len {
		byte := bytes[i]
		if state.remaining > 0 {
			if byte < state.lower || byte > state.upper {
				return false
			}
			state.remaining--
			state.lower = 0x80
			state.upper = 0xbf
		} else if byte < 0x80 {
			continue
		} else if byte >= 0xc2 && byte <= 0xdf {
			state.remaining = 1
		} else if byte >= 0xe0 && byte <= 0xef {
			state.remaining = 2
			if byte == 0xe0 {
				state.lower = 0xa0
			}
			if byte == 0xed {
				state.upper = 0x9f
			}
		} else if byte >= 0xf0 && byte <= 0xf4 {
			state.remaining = 3
			if byte == 0xf0 {
				state.lower = 0x90
			}
			if byte == 0xf4 {
				state.upper = 0x8f
			}
		} else {
			return false
		}
	}
	return true
}

fn close_code_valid(code int) bool {
	return code in [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014]
		|| (code >= 3000 && code <= 4999)
}

// FrameDecoder decodes masked client frames without any socket I/O. One instance
// belongs to one connection: the fragment buffer and the UTF-8 state are the
// message that is being reassembled. A failure is terminal and carries the close
// code the plugin must send.
struct FrameDecoder {
mut:
	max_message     int
	fragment        []u8
	fragment_opcode u8
	text_state      Utf8State
	failure_code    int
	failure_reason  string
}

fn (mut d FrameDecoder) fail(code int, reason string) DecodedFrame {
	d.failure_code = code
	d.failure_reason = reason
	return DecodedFrame{
		kind:       .failure
		close_code: code
		reason:     reason
	}
}

// decode consumes at most one complete frame. Declared lengths are checked before
// anything is allocated, a complete payload is unmasked in place, fragments are
// joined and text is validated, and the reserved bits, the opcodes, the control
// frame limits and the canonical length encoding are all enforced. Incomplete
// input is not modified, so the caller keeps the bytes and retries.
fn (mut d FrameDecoder) decode(mut input []u8) DecodedFrame {
	if d.failure_code != 0 {
		return DecodedFrame{
			kind:       .failure
			close_code: d.failure_code
			reason:     d.failure_reason
		}
	}
	if d.max_message < 1 {
		return d.fail(1009, 'message limit')
	}
	if input.len < 2 {
		return DecodedFrame{}
	}
	first, second := input[0], input[1]
	opcode := first & 15
	fin := first & 128 != 0
	// The mask bit is set on every client frame; a reserved bit or an unknown
	// opcode is a protocol error. A control frame is never fragmented and never
	// carries more than 125 bytes.
	if first & 112 != 0 || second & 128 == 0 || opcode !in [op_continuation, op_text, op_binary,
		op_close, op_ping, op_pong] || (opcode >= 8 && (!fin || second & 127 > 125)) {
		return d.fail(1002, 'invalid frame header')
	}
	mut length := u64(second & 127)
	extra := if length == 126 {
		2
	} else if length == 127 {
		8
	} else {
		0
	}
	if input.len < 2 + extra {
		return DecodedFrame{}
	}
	if extra > 0 {
		length = 0
		for i in 0 .. extra {
			length = (length << 8) | input[2 + i]
		}
		// A length that fits the short form but is encoded in the long one is a
		// protocol error, not a longer frame.
		if (extra == 2 && length < 126) || (extra == 8 && (length <= 65535 || length >> 63 != 0)) {
			return d.fail(1002, 'non-canonical frame length')
		}
	}
	if opcode < 8 {
		if (opcode == op_continuation && d.fragment_opcode == 0)
			|| (opcode != op_continuation && d.fragment_opcode != 0) {
			return d.fail(1002, 'invalid continuation')
		}
		if length > u64(d.max_message - d.fragment.len) {
			return d.fail(1009, 'message too large')
		}
	}
	header := 6 + extra
	if input.len < header || length > u64(input.len - header) {
		return DecodedFrame{}
	}
	end := header + int(length)
	mut payload := unsafe { input[header..end] }
	unmask(mut payload, input[header - 4..header])
	if opcode >= 8 {
		if opcode == op_close {
			if payload.len == 1 {
				return d.fail(1002, 'invalid close payload')
			}
			if payload.len >= 2 {
				code := (int(payload[0]) << 8) | int(payload[1])
				if !close_code_valid(code) {
					return d.fail(1002, 'invalid close code')
				}
				if !utf8.validate(unsafe { &u8(payload.data) + 2 }, payload.len - 2) {
					return d.fail(1007, 'invalid close UTF-8')
				}
			}
		}
		return DecodedFrame{
			kind:     .control
			consumed: end
			opcode:   opcode
			payload:  payload
		}
	}
	if fin && d.fragment_opcode == 0 {
		if opcode == op_text && !utf8.validate(payload.data, payload.len) {
			return d.fail(1007, 'invalid text UTF-8')
		}
		return DecodedFrame{
			kind:     .message
			consumed: end
			opcode:   opcode
			payload:  payload
		}
	}
	if opcode != op_continuation {
		d.fragment_opcode = opcode
		d.fragment.clear()
		d.text_state = Utf8State{}
	}
	if d.fragment_opcode == op_text {
		if !d.text_state.accept(payload) || (fin && d.text_state.remaining != 0) {
			return d.fail(1007, 'invalid fragmented text UTF-8')
		}
	}
	grow_heap(mut d.fragment, d.fragment.len + payload.len)
	d.fragment << payload
	if !fin {
		return DecodedFrame{
			kind:     .need_more
			consumed: end
		}
	}
	message_opcode := d.fragment_opcode
	d.fragment_opcode = 0
	return DecodedFrame{
		kind:     .message
		consumed: end
		opcode:   message_opcode
		payload:  d.fragment
	}
}

// unmask applies the four-byte mask of a client frame in place.
fn unmask(mut payload []u8, mask []u8) {
	for i in 0 .. payload.len {
		payload[i] ^= mask[i & 3]
	}
}

// grow_heap grows `buf` to at least `needed` bytes on the ordinary heap when the
// build uses `-prealloc`. Connection buffers outlive the request and are grown on
// the hub loop thread, whose default allocator is that thread's arena; growing
// there would leave every outgrown buffer in the arena for the process lifetime.
// The old buffer is released while the heap is active, so a no-GC build does not
// leak it either.
fn grow_heap[T](mut buf []T, needed int) {
	if buf.cap >= needed {
		return
	}
	$if prealloc {
		old := buf
		unsafe {
			token := prealloc_heap_begin()
			buf.ensure_cap(needed)
			old.free()
			prealloc_heap_end(token)
		}
	} $else {
		buf.ensure_cap(needed)
	}
}

// free_heap releases a heap-owned array under the same policy as `grow_heap`.
fn free_heap[T](a []T) {
	if a.data == unsafe { nil } {
		return
	}
	mut owned := a
	$if prealloc {
		unsafe {
			token := prealloc_heap_begin()
			owned.free()
			prealloc_heap_end(token)
		}
	} $else {
		unsafe { owned.free() }
	}
}

// append_frame appends one unmasked server frame to `out`. A server frame never
// carries a mask, and the length uses the shortest canonical form. The caller
// clears `out` before reusing it; the buffer keeps its capacity across frames.
fn append_frame(mut out []u8, opcode u8, payload []u8) {
	out << 0x80 | opcode
	if payload.len < 126 {
		out << u8(payload.len)
	} else if payload.len <= 65535 {
		out << 126
		out << u8(payload.len >> 8)
		out << u8(payload.len & 0xff)
	} else {
		out << 127
		for i := 7; i >= 0; i-- {
			out << u8((u64(payload.len) >> (u64(i) * 8)) & 0xff)
		}
	}
	out << payload
}

// append_close_frame appends a close frame with a two-byte status code and a
// reason already truncated to the control-frame limit. The payload is at most
// 125 bytes, so the length always fits the short form and no temporary payload
// array is allocated.
fn append_close_frame(mut out []u8, code int, reason []u8) {
	out << 0x80 | op_close
	out << u8(2 + reason.len)
	out << u8((code >> 8) & 0xff)
	out << u8(code & 0xff)
	out << reason
}

// frame_bytes builds one unmasked server frame into a fresh buffer. It is the
// one-shot form used by broadcast; the per-connection writer appends into its
// reusable buffer instead.
fn frame_bytes(opcode u8, payload []u8) []u8 {
	mut out := []u8{cap: payload.len + 10}
	append_frame(mut out, opcode, payload)
	return out
}
