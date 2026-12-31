module http2

fn bytes_from_hex(text string) []u8 {
	mut out := []u8{cap: text.len / 2}
	mut i := 0
	for i + 1 < text.len {
		hi := hex_nibble(text[i])
		lo := hex_nibble(text[i + 1])
		out << u8((hi << 4) | lo)
		i += 2
	}
	return out
}

fn hex_nibble(c u8) int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return 0
}

fn to_hex(bytes []u8) string {
	mut out := []u8{cap: bytes.len * 2}
	digits := '0123456789abcdef'
	for b in bytes {
		out << digits[b >> 4]
		out << digits[b & 0xf]
	}
	return out.bytestr()
}

fn test_huffman_rfc_vectors() ! {
	assert to_hex(huffman_encode('www.example.com'.bytes())) == 'f1e3c2e5f23a6ba0ab90f4ff'
	assert huffman_decode(bytes_from_hex('f1e3c2e5f23a6ba0ab90f4ff'))! == 'www.example.com'
	assert to_hex(huffman_encode('no-cache'.bytes())) == 'a8eb10649cbf'
	assert huffman_decode(bytes_from_hex('a8eb10649cbf'))! == 'no-cache'
	assert to_hex(huffman_encode('custom-key'.bytes())) == '25a849e95ba97d7f'
	assert huffman_decode(bytes_from_hex('25a849e95ba97d7f'))! == 'custom-key'
	assert to_hex(huffman_encode('custom-value'.bytes())) == '25a849e95bb8e8b4bf'
	assert huffman_decode(bytes_from_hex('25a849e95bb8e8b4bf'))! == 'custom-value'
	assert huffman_decode([]u8{})! == ''
}

fn test_huffman_rejects_bad_padding_and_eos() {
	// 'a' is 00011 (5 bits); padded with zeros instead of ones is invalid.
	if _ := huffman_decode([u8(0x18)]) {
		assert false
	} else {
		assert err.msg().contains('padding')
	}
	// The EOS code is 30 one bits; its prefix is not a complete code.
	if _ := huffman_decode([u8(0xff), 0xff, 0xff, 0xff]) {
		assert false
	}
}

fn test_hpack_static_indexed_and_literal_rfc_vectors() ! {
	mut dec := new_hpack_decoder()
	mut out := []HeaderField{}
	dec.decode(bytes_from_hex('828684410f7777772e6578616d706c652e636f6d'), mut out, 0)!
	assert out.len == 4
	assert out[0].name == ':method' && out[0].value == 'GET'
	assert out[1].name == ':scheme' && out[1].value == 'http'
	assert out[2].name == ':path' && out[2].value == '/'
	assert out[3].name == ':authority' && out[3].value == 'www.example.com'
	// Second block uses dynamic index 62 for :authority and cached :method.
	dec.decode(bytes_from_hex('828684be58086e6f2d6361636865'), mut out, 0)!
	assert out.len == 5
	assert out[3].name == ':authority' && out[3].value == 'www.example.com'
	assert out[4].name == 'cache-control' && out[4].value == 'no-cache'
}

fn test_hpack_encoder_round_trip_and_eviction() ! {
	mut enc := new_hpack_encoder()
	mut dec := new_hpack_decoder()
	mut block := []u8{}
	mut headers := [
		HeaderField{ name: ':status', value: '200' },
		HeaderField{ name: 'content-type', value: 'text/plain; charset=utf-8' },
		HeaderField{ name: 'x-test', value: 'value' },
		HeaderField{ name: 'set-cookie', value: 'a=b; Path=/; HttpOnly' },
	]!
	enc.encode(headers, mut block)!
	mut out := []HeaderField{}
	dec.decode(block, mut out, 0)!
	assert out.len == headers.len
	for i in 0 .. headers.len {
		assert out[i].name == headers[i].name
		assert out[i].value == headers[i].value
	}
	// The first status field is a static indexed field: one byte.
	assert block[0] == 0x88
	// Sensitive set-cookie must not have entered the dynamic table.
	assert enc.table.len() == 2
	// Shrinking the table evicts old entries and signals the update.
	enc.set_peer_max_table_size(64)
	block.clear()
	enc.encode([HeaderField{ name: 'x-small', value: 'ok' }], mut block)!
	dec.set_max_table_size(64)
	dec.decode(block, mut out, 0)!
	assert out.len == 1 && out[0].name == 'x-small' && out[0].value == 'ok'
	assert (block[0] & 0xe0) == 0x20
}

fn test_hpack_rejects_invalid_index_and_size_update() {
	mut dec := new_hpack_decoder()
	mut out := []HeaderField{}
	if _ := dec.decode([u8(0x80)], mut out, 0) {
		assert false
	} else {
		assert err.msg().contains('index 0')
	}
	if _ := dec.decode([u8(0xff), 0x00], mut out, 0) {
		assert false
	} else {
		assert err.msg().contains('out of range')
	}
	// A size update after a field is invalid.
	if _ := dec.decode(bytes_from_hex('8220'), mut out, 0) {
		assert false
	} else {
		assert err.msg().contains('size update')
	}
	if _ := dec.decode([u8(0x3f), 0xe2, 0x1f], mut out, 0) {
		assert false
	} else {
		assert err.msg().contains('exceeds')
	}
}

fn test_hpack_header_list_limit() {
	mut dec := new_hpack_decoder()
	mut out := []HeaderField{}
	if _ := dec.decode(bytes_from_hex('828684410f7777772e6578616d706c652e636f6d'), mut out, 20) {
		assert false
	} else {
		assert err.msg().contains('header list')
	}
}
