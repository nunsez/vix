module ws

// client_frame builds a masked client frame. Every frame a client sends is
// masked, so the decoder is exercised with the wire shape it actually sees.
fn client_frame(opcode u8, payload []u8, fin bool) []u8 {
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	mut out := []u8{cap: payload.len + 8}
	out << (if fin { u8(0x80) } else { u8(0) }) | opcode
	if payload.len < 126 {
		out << 0x80 | u8(payload.len)
	} else if payload.len <= 65535 {
		out << 0x80 | 126
		out << u8(payload.len >> 8)
		out << u8(payload.len & 0xff)
	} else {
		out << 0x80 | 127
		for i := 7; i >= 0; i-- {
			out << u8((u64(payload.len) >> (u64(i) * 8)) & 0xff)
		}
	}
	out << mask
	for i, byte in payload {
		out << byte ^ mask[i & 3]
	}
	return out
}

fn test_decodes_one_masked_text_frame() {
	mut d := FrameDecoder{
		max_message: 64
	}
	mut input := client_frame(op_text, 'hello'.bytes(), true)
	frame := d.decode(mut input)
	assert frame.kind == .message
	assert frame.opcode == op_text
	assert frame.consumed == input.len
	assert frame.payload == 'hello'.bytes()
}

fn test_incomplete_frame_is_kept() {
	mut d := FrameDecoder{
		max_message: 64
	}
	full := client_frame(op_text, 'hello'.bytes(), true)
	mut input := full[..3].clone()
	frame := d.decode(mut input)
	assert frame.kind == .need_more
	assert frame.consumed == 0
}

fn test_fragments_are_joined() {
	mut d := FrameDecoder{
		max_message: 64
	}
	mut first := client_frame(op_text, 'he'.bytes(), false)
	a := d.decode(mut first)
	assert a.kind == .need_more
	assert a.consumed == first.len
	mut second := client_frame(op_continuation, 'llo'.bytes(), true)
	b := d.decode(mut second)
	assert b.kind == .message
	assert b.opcode == op_text
	assert b.payload == 'hello'.bytes()
	assert d.fragment.len == 0, 'a delivered fragment buffer must not stay charged'
}

fn test_fragment_budget_rejects_overflow() {
	mut b := WsBudget{}
	assert b.acquire(ws_held_max), 'the full budget must be accepted'
	assert !b.acquire(1), 'one byte over the budget must be refused'
	b.release(ws_held_max)
	assert b.acquire(1), 'released bytes must be available again'
	b.release(1)
}

fn test_ping_is_a_control_frame() {
	mut d := FrameDecoder{
		max_message: 64
	}
	mut input := client_frame(op_ping, 'p'.bytes(), true)
	frame := d.decode(mut input)
	assert frame.kind == .control
	assert frame.opcode == op_ping
	assert frame.payload == 'p'.bytes()
}

fn test_a_message_over_the_limit_fails_with_1009() {
	mut d := FrameDecoder{
		max_message: 4
	}
	mut input := client_frame(op_text, 'hello'.bytes(), true)
	frame := d.decode(mut input)
	assert frame.kind == .failure
	assert frame.close_code == 1009
}

fn test_invalid_text_fails_with_1007() {
	mut d := FrameDecoder{
		max_message: 64
	}
	mut input := client_frame(op_text, [u8(0xff), 0xfe], true)
	frame := d.decode(mut input)
	assert frame.kind == .failure
	assert frame.close_code == 1007
}

fn test_non_canonical_length_fails_with_1002() {
	mut d := FrameDecoder{
		max_message: 64
	}
	// A two-byte length of 5, which the short form could carry.
	mut input := [u8(0x81), 0xfe, 0x00, 0x05, 0x37, 0xfa, 0x21, 0x3d, 0x00, 0x00, 0x00, 0x00, 0x00]
	frame := d.decode(mut input)
	assert frame.kind == .failure
	assert frame.close_code == 1002
}

fn test_server_frame_uses_the_shortest_length() {
	assert frame_bytes(op_text, 'hi'.bytes()) == [u8(0x81), 0x02, `h`, `i`]
	big := []u8{len: 200, init: 7}
	frame := frame_bytes(op_binary, big)
	assert frame[0] == 0x82
	assert frame[1] == 126
	assert frame[2] == 0
	assert frame[3] == 200
	assert frame.len == 4 + 200
}

fn test_truncate_utf8_keeps_a_whole_rune() {
	assert truncate_utf8('abc'.bytes(), 2).bytestr() == 'ab'
	// 'é' is two bytes: a cut after the first byte drops the whole rune.
	assert truncate_utf8('é'.bytes(), 1).len == 0
	assert truncate_utf8('aé'.bytes(), 2).bytestr() == 'a'
	assert truncate_utf8('abc'.bytes(), 10).bytestr() == 'abc'
}

fn test_close_code_validation() {
	assert close_code_valid(1000)
	assert close_code_valid(4000)
	assert !close_code_valid(999)
	assert !close_code_valid(1005)
	assert !close_code_valid(5000)
}

fn test_append_frame_reuses_the_buffer() {
	mut out := []u8{cap: 64}
	append_frame(mut out, op_text, 'hi'.bytes())
	assert out == [u8(0x81), 0x02, `h`, `i`]
	first := out.data
	out.clear()
	append_frame(mut out, op_text, 'hi'.bytes())
	assert out.data == first, 'expected append_frame to reuse the buffer capacity'
}

// test_unmask_matches_bytewise_for_every_alignment checks the word-at-a-time
// unmask against the byte loop for lengths that exercise every tail and a mask
// whose bytes differ, so a repeated-word endianness mistake cannot pass.
fn test_unmask_matches_bytewise_for_every_alignment() {
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	for len in 0 .. 33 {
		mut payload := []u8{len: len, init: u8(len * 7 + 3)}
		mut expected := payload.clone()
		for i in 0 .. expected.len {
			expected[i] ^= mask[i & 3]
		}
		unmask(mut payload, mask)
		assert payload == expected, 'unmask differs at length ${len}'
	}
}

// test_unmask_allocates_nothing pins the mask word to the stack. A dynamic
// array literal for it allocates once per frame, which dominated the small-frame
// echo pipeline even though the XOR work itself is trivial.
fn test_unmask_allocates_nothing() {
	if !heap_is_accounted() {
		return
	}
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	mut payload := 'hello'.bytes()
	for _ in 0 .. 100 {
		unmask(mut payload, mask)
	}
	before := gc_heap_usage().total_bytes
	for _ in 0 .. 10_000 {
		unmask(mut payload, mask)
	}
	after := gc_heap_usage().total_bytes
	assert after == before, 'unmask allocated ${after - before} bytes'
}

// heap_is_accounted asks the heap whether an allocation measurement is
// meaningful: a no-GC build reports no usage, so the test would pass without
// proving anything.
fn heap_is_accounted() bool {
	$if vgc ? {
		return gc_heap_usage().total_bytes > 0
	} $else $if gcboehm ? {
		return gc_heap_usage().total_bytes > 0
	} $else {
		return false
	}
}

// test_valid_utf8_fast_path_matches_the_full_validator covers ASCII, multibyte,
// truncated and invalid sequences through the word-scanning wrapper.
fn test_valid_utf8_fast_path_matches_the_full_validator() {
	valid := ['', 'hello', 'a'.repeat(100), 'héllo', '日本語', '😀', 'aé'.repeat(20)]
	for s in valid {
		bytes := s.bytes()
		assert valid_utf8(bytes.data, bytes.len), 'valid text rejected: ${s}'
	}
	invalid := [
		[u8(0xff), 0xfe],
		[u8(0xc3)],
		[u8(0xc0), 0x80],
		[u8(0xed), 0xa0, 0x80],
		[u8(0xf4), 0x90, 0x80, 0x80],
		[u8(0xe2), 0x82],
		[u8(0x80)],
	]
	for bytes in invalid {
		assert !valid_utf8(bytes.data, bytes.len), 'invalid UTF-8 accepted'
	}
}

// test_fragmented_utf8_keeps_state_after_ascii_chunks checks that the ASCII fast
// path in Utf8State.accept stops before a rune split across fragments.
fn test_fragmented_utf8_keeps_state_after_ascii_chunks() {
	mut d := FrameDecoder{
		max_message: 128
	}
	mut first := client_frame(op_text, 'abcdefgh'.bytes(), false)
	a := d.decode(mut first)
	assert a.kind == .need_more
	// The first byte of 'é' ends the fragment; the continuation byte arrives in
	// the next one.
	mut second := client_frame(op_continuation, [u8(0xc3)], false)
	b := d.decode(mut second)
	assert b.kind == .need_more
	mut third := client_frame(op_continuation, [u8(0xa9)], true)
	c := d.decode(mut third)
	assert c.kind == .message
	assert c.payload == 'abcdefghé'.bytes()
}
