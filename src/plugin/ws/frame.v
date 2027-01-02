module ws

import encoding.utf8
import vix.internal.heap as vheap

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

// ascii_high_bits is the high bit of every byte in a 64-bit word. A word ANDed
// with it is zero exactly when all eight bytes are ASCII.
const ascii_high_bits = u64(0x8080808080808080)

@[inline]
fn load_u32(p &u8) u32 {
	mut word := u32(0)
	unsafe { vmemcpy(&word, p, int(sizeof(u32))) }
	return word
}

@[inline]
fn load_u64(p &u8) u64 {
	mut word := u64(0)
	unsafe { vmemcpy(&word, p, int(sizeof(u64))) }
	return word
}

// valid_utf8 checks a complete text payload. Most WebSocket traffic is ASCII,
// and the word scan proves that in one load per eight bytes; only a payload with
// a high bit falls back to the full validator, starting at that byte so an ASCII
// prefix is not scanned twice.
fn valid_utf8(data &u8, len int) bool {
	mut i := 0
	for i + 8 <= len {
		if unsafe { load_u64(&u8(data) + i) } & ascii_high_bits != 0 {
			return utf8.validate(unsafe { &u8(data) + i }, len - i)
		}
		i += 8
	}
	for i < len {
		if unsafe { *(&u8(data) + i) } >= 0x80 {
			return utf8.validate(unsafe { &u8(data) + i }, len - i)
		}
		i++
	}
	return true
}

// accept checks the bytes of one fragment and keeps the unfinished rune state.
@[direct_array_access]
fn (mut state Utf8State) accept(bytes []u8) bool {
	// Index the slice instead of `for byte in bytes`: the latter compiles to a
	// bounds-checked `array_get` call per byte, while `bytes[i]` is a direct load
	// under `-prod`. This runs on every text payload, so the difference is real.
	mut i := 0
	if state.remaining == 0 {
		for i + 8 <= bytes.len {
			if unsafe { load_u64(&u8(bytes.data) + i) } & ascii_high_bits != 0 {
				break
			}
			i += 8
		}
	}
	for i < bytes.len {
		byte := bytes[i]
		if state.remaining > 0 {
			if byte < state.lower || byte > state.upper {
				return false
			}
			state.remaining--
			state.lower = 0x80
			state.upper = 0xbf
		} else if byte < 0x80 {
			// ASCII byte: no state change.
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
		i++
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
	if first & 112 != 0 || second & 128 == 0
		|| (opcode != op_continuation && opcode != op_text && opcode != op_binary
			&& opcode != op_close && opcode != op_ping && opcode != op_pong)
		|| (opcode >= 8 && (!fin || second & 127 > 125)) {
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
				if !valid_utf8(unsafe { &u8(payload.data) + 2 }, payload.len - 2) {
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
		if opcode == op_text && !valid_utf8(payload.data, payload.len) {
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
	vheap.grow(mut d.fragment, d.fragment.len + payload.len)
	d.fragment << payload
	if !fin {
		return DecodedFrame{
			kind:     .need_more
			consumed: end
		}
	}
	message_opcode := d.fragment_opcode
	d.fragment_opcode = 0
	frag_payload := d.fragment
	// The payload slice keeps the bytes and length; clearing the decoder's view
	// lets the next fragmented message reuse the capacity and tells the loop that
	// no fragment bytes are held any more.
	d.fragment.clear()
	return DecodedFrame{
		kind:     .message
		consumed: end
		opcode:   message_opcode
		payload:  frag_payload
	}
}

// unmask applies the four-byte mask of a client frame in place. Eight bytes at a
// time are XORed with the repeated mask word; short payloads and the tail use the
// byte loop. The mask word is a fixed array, not a dynamic one: a dynamic array
// literal allocates on every frame, which costs more than the byte loop on the
// small frames of a pipelined echo.
@[direct_array_access]
fn unmask(mut payload []u8, mask []u8) {
	n := payload.len
	mut i := 0
	if n >= 8 {
		// Duplicating the four-byte mask into both halves of a u64 works in the
		// native byte order, so the word load stays portable.
		m32 := load_u32(mask.data)
		m64 := u64(m32) | (u64(m32) << 32)
		for i + 8 <= n {
			unsafe {
				ptr := &u8(payload.data) + i
				mut word := u64(0)
				vmemcpy(&word, ptr, int(sizeof(u64)))
				word ^= m64
				vmemcpy(ptr, &word, int(sizeof(u64)))
			}
			i += 8
		}
	}
	for i < n {
		payload[i] ^= mask[i & 3]
		i++
	}
}

// frame_head writes the header of one unmasked server frame into `head` and
// returns its length. The length uses the shortest canonical form.
@[direct_array_access]
fn frame_head(mut head [10]u8, opcode u8, n int) int {
	head[0] = 0x80 | opcode
	if n < 126 {
		head[1] = u8(n)
		return 2
	}
	if n <= 65535 {
		head[1] = 126
		head[2] = u8(n >> 8)
		head[3] = u8(n & 0xff)
		return 4
	}
	head[1] = 127
	for i in 0 .. 8 {
		head[2 + i] = u8((u64(n) >> (u64(7 - i) * 8)) & 0xff)
	}
	return 10
}

// append_frame appends one unmasked server frame to `out`. A server frame never
// carries a mask, and the length uses the shortest canonical form. The caller
// clears `out` before reusing it; the buffer keeps its capacity across frames.
fn append_frame(mut out []u8, opcode u8, payload []u8) {
	mut head := [10]u8{}
	hlen := frame_head(mut head, opcode, payload.len)
	out << head[..hlen]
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
// one-shot form used by broadcast; the per-connection writer builds its header
// on the stack and queues it with the payload instead.
fn frame_bytes(opcode u8, payload []u8) []u8 {
	mut out := []u8{cap: payload.len + 10}
	append_frame(mut out, opcode, payload)
	return out
}
