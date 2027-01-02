module http2

// huffman_encoded_len returns the number of bytes the Huffman encoding of
// `input` occupies, so an encoder can choose the shorter representation.
pub fn huffman_encoded_len(input []u8) int {
	mut bits := 0
	for b in input {
		bits += int(huffman_code_lens[b])
	}
	return (bits + 7) / 8
}

// huffman_encode returns the RFC 7541 Section 5.2 encoding of `input`, padded
// with the most significant bits of the EOS code (all ones).
pub fn huffman_encode(input []u8) []u8 {
	mut out := []u8{cap: huffman_encoded_len(input)}
	append_huffman(mut out, input)
	return out
}

fn append_huffman(mut out []u8, input []u8) {
	mut acc := u64(0)
	mut nbits := 0
	for b in input {
		clen := int(huffman_code_lens[b])
		acc = (acc << u64(clen)) | u64(huffman_codes[b])
		nbits += clen
		for nbits >= 8 {
			nbits -= 8
			out << u8((acc >> u64(nbits)) & 0xff)
		}
		if nbits == 0 {
			acc = 0
		} else {
			acc &= (u64(1) << u64(nbits)) - 1
		}
	}
	if nbits > 0 {
		pad := 8 - nbits
		out << u8(((acc << u64(pad)) | ((u64(1) << u64(pad)) - 1)) & 0xff)
	}
}

// huffman_decode decodes an RFC 7541 Huffman string. It rejects an explicit EOS
// symbol, padding longer than seven bits and padding that is not all ones.
pub fn huffman_decode(input []u8) !string {
	mut out := []u8{cap: input.len + input.len / 2}
	mut pos := 0
	mut acc := u64(0)
	mut nbits := 0
	for {
		for nbits < huffman_table_bits && pos < input.len {
			acc = (acc << 8) | u64(input[pos])
			pos++
			nbits += 8
		}
		if nbits == 0 {
			break
		}
		if nbits >= huffman_table_bits {
			look := int((acc >> u64(nbits - huffman_table_bits)) & huffman_table_mask)
			entry := huffman_decode_table[look]
			if entry != huffman_invalid_entry {
				sym := int(entry >> 8)
				clen := int(entry & 0xff)
				if sym == 256 {
					return error('huffman: EOS symbol encountered')
				}
				out << u8(sym)
				nbits -= clen
				acc = if nbits == 0 { u64(0) } else { acc & ((u64(1) << u64(nbits)) - 1) }
				continue
			}
		} else {
			pad := huffman_table_bits - nbits
			look := int(((acc & ((u64(1) << u64(nbits)) - 1)) << u64(pad)) | ((u64(1) << u64(pad)) - 1))
			entry := huffman_decode_table[look]
			if entry != huffman_invalid_entry {
				sym := int(entry >> 8)
				clen := int(entry & 0xff)
				if clen <= nbits {
					if sym == 256 {
						return error('huffman: EOS symbol encountered')
					}
					out << u8(sym)
					nbits -= clen
					acc = if nbits == 0 { u64(0) } else { acc & ((u64(1) << u64(nbits)) - 1) }
					continue
				}
			}
		}
		// Long codes and the tail of the stream use the canonical per-length
		// index. It is O(1) per bit and only runs when the 12-bit table has no
		// complete code.
		mut cur := u64(0)
		mut consumed := 0
		mut found := false
		for l in 1 .. 31 {
			if consumed >= nbits {
				if pos < input.len {
					acc = (acc << 8) | u64(input[pos])
					pos++
					nbits += 8
				} else {
					break
				}
			}
			bit := (acc >> u64(nbits - 1 - consumed)) & 1
			cur = (cur << 1) | bit
			consumed++
			if huffman_count[l] > 0 {
				first := u64(huffman_first_code[l])
				if cur >= first && cur < first + u64(huffman_count[l]) {
					idx := int(huffman_first_index[l]) + int(cur - first)
					sym := int(huffman_symbols[idx])
					if sym == 256 {
						return error('huffman: EOS symbol encountered')
					}
					out << u8(sym)
					found = true
					break
				}
			}
		}
		if found {
			nbits -= consumed
			acc = if nbits == 0 { u64(0) } else { acc & ((u64(1) << u64(nbits)) - 1) }
			continue
		}
		// No complete code: the bits consumed while looking for one can only be
		// the final padding, which must be fewer than 8 bits and all ones.
		if pos < input.len || consumed >= 8 {
			return error('huffman: invalid code')
		}
		if consumed > 0 {
			mask := (u64(1) << u64(consumed)) - 1
			if cur & mask != mask {
				return error('huffman: invalid padding')
			}
		}
		break
	}
	return out.bytestr()
}
