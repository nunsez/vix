module http2

// HeaderField is one HPACK name/value pair. Names are lowercase on the wire.
pub struct HeaderField {
pub:
	name  string
	value string
}

// HpackEntry is one dynamic table entry.
struct HpackEntry {
	name  string
	value string
}

// HpackTable is the dynamic table shared by the decoder and encoder logic.
// Entries are stored oldest first with `start` marking the oldest live entry, so
// eviction and insertion are amortized O(1) instead of shifting the slice.
struct HpackTable {
mut:
	entries  []HpackEntry
	start    int
	size     int
	max_size int
	limit    int
}

fn new_hpack_table() HpackTable {
	return HpackTable{
		max_size: 4096
		limit:    4096
	}
}

fn hpack_entry_size(name string, value string) int {
	return name.len + value.len + 32
}

fn (t &HpackTable) len() int {
	return t.entries.len - t.start
}

fn (mut t HpackTable) compact() {
	if t.start == 0 {
		return
	}
	if t.start < 256 && t.start * 2 < t.entries.len {
		return
	}
	mut kept := []HpackEntry{cap: t.len()}
	for i in t.start .. t.entries.len {
		kept << t.entries[i]
	}
	t.entries = kept
	t.start = 0
}

fn (mut t HpackTable) evict() {
	for t.size > t.max_size && t.len() > 0 {
		e := t.entries[t.start]
		t.size -= hpack_entry_size(e.name, e.value)
		t.start++
	}
	if t.len() == 0 {
		t.entries.clear()
		t.start = 0
		t.size = 0
	} else {
		t.compact()
	}
}

fn (mut t HpackTable) clear() {
	t.entries.clear()
	t.start = 0
	t.size = 0
}

fn (mut t HpackTable) add(name string, value string) {
	size := hpack_entry_size(name, value)
	if size > t.max_size {
		t.clear()
		return
	}
	t.evict()
	for t.size + size > t.max_size && t.len() > 0 {
		e := t.entries[t.start]
		t.size -= hpack_entry_size(e.name, e.value)
		t.start++
	}
	t.entries << HpackEntry{
		name:  name
		value: value
	}
	t.size += size
	t.compact()
}

fn (t &HpackTable) get(index int) !HpackEntry {
	if index <= 0 {
		return error('hpack: table index 0 is invalid')
	}
	if index <= hpack_static.len {
		e := hpack_static[index - 1]
		return HpackEntry{
			name:  e.name
			value: e.value
		}
	}
	dyn := index - hpack_static.len - 1
	if dyn < 0 || dyn >= t.len() {
		return error('hpack: dynamic table index ${index} is out of range')
	}
	return t.entries[t.entries.len - 1 - dyn]
}

fn (t &HpackTable) find_exact(name string, value string) int {
	for i, e in hpack_static {
		if e.name == name && e.value == value {
			return i + 1
		}
	}
	for i := t.len() - 1; i >= 0; i-- {
		e := t.entries[t.entries.len - 1 - (t.len() - 1 - i)]
		if e.name == name && e.value == value {
			return hpack_static.len + (t.len() - i)
		}
	}
	return 0
}

fn (t &HpackTable) find_name(name string) int {
	for i, e in hpack_static {
		if e.name == name {
			return i + 1
		}
	}
	for i := t.len() - 1; i >= 0; i-- {
		e := t.entries[t.entries.len - 1 - (t.len() - 1 - i)]
		if e.name == name {
			return hpack_static.len + (t.len() - i)
		}
	}
	return 0
}

fn append_int(mut out []u8, value u64, prefix_bits int, first_prefix u8) {
	mask := u64((1 << prefix_bits) - 1)
	if value < mask {
		out << u8(first_prefix | u8(value))
		return
	}
	out << u8(first_prefix | u8(mask))
	mut v := value - mask
	for v >= 128 {
		out << u8((v & 0x7f) | 0x80)
		v >>= 7
	}
	out << u8(v)
}

fn decode_int(src []u8, start int, prefix_bits int) !(u64, int) {
	if start >= src.len {
		return error('hpack: truncated integer')
	}
	mask := u64((1 << prefix_bits) - 1)
	mut pos := start
	value := u64(src[pos]) & mask
	pos++
	if value < mask {
		return value, pos
	}
	mut shift := 0
	mut result := value
	for {
		if pos >= src.len {
			return error('hpack: truncated integer continuation')
		}
		b := src[pos]
		pos++
		if shift > 28 {
			return error('hpack: integer is too large')
		}
		result += u64(b & 0x7f) << shift
		if result > 0xffffffff {
			return error('hpack: integer overflows 32 bits')
		}
		if b & 0x80 == 0 {
			break
		}
		shift += 7
		if shift > 35 {
			return error('hpack: integer continuation is too long')
		}
	}
	return result, pos
}

fn append_string(mut out []u8, s string) {
	if s.len == 0 {
		out << u8(0)
		return
	}
	bytes := unsafe { s.str.vbytes(s.len) }
	hlen := huffman_encoded_len(bytes)
	if hlen < s.len {
		append_int(mut out, u64(hlen), 7, 0x80)
		append_huffman(mut out, bytes)
	} else {
		append_int(mut out, u64(s.len), 7, 0x00)
		out << bytes
	}
}

fn decode_string(src []u8, start int) !(string, int) {
	if start >= src.len {
		return error('hpack: truncated string')
	}
	huff := (src[start] & 0x80) != 0
	n, mut pos := decode_int(src, start, 7)!
	len := int(n)
	if len < 0 || len > src.len - pos {
		return error('hpack: string length exceeds the header block')
	}
	raw := src[pos..pos + len]
	pos += len
	if huff {
		decoded := huffman_decode(raw)!
		return decoded, pos
	}
	return raw.bytestr(), pos
}

// HpackDecoder decodes header blocks on one HTTP/2 connection. Its dynamic
// table persists across streams, as HPACK requires.
pub struct HpackDecoder {
mut:
	table HpackTable
}

// new_hpack_decoder creates a decoder with the default 4096-byte table.
pub fn new_hpack_decoder() HpackDecoder {
	return HpackDecoder{
		table: new_hpack_table()
	}
}

// set_max_table_size applies the local SETTINGS_HEADER_TABLE_SIZE. The decoder
// refuses peer dynamic table size updates larger than this limit.
pub fn (mut d HpackDecoder) set_max_table_size(size int) {
	d.table.limit = size
	if d.table.max_size > size {
		d.table.max_size = size
		d.table.evict()
	}
}

// decode decodes one complete header block into `out`, enforcing the optional
// decoded header list size limit (name + value + 32 bytes per field).
pub fn (mut d HpackDecoder) decode(block []u8, mut out []HeaderField, max_header_list_size int) ! {
	out.clear()
	mut pos := 0
	mut list_size := 0
	mut at_start := true
	for pos < block.len {
		b := block[pos]
		if b & 0x80 != 0 {
			idx, next := decode_int(block, pos, 7)!
			pos = next
			if idx == 0 {
				return error('hpack: indexed field index 0 is invalid')
			}
			e := d.table.get(int(idx))!
			list_size += hpack_entry_size(e.name, e.value)
			if max_header_list_size > 0 && list_size > max_header_list_size {
				return error('hpack: decoded header list exceeds ${max_header_list_size} bytes')
			}
			out << HeaderField{
				name:  e.name
				value: e.value
			}
			at_start = false
		} else if b & 0x40 != 0 {
			at_start = false
			idx, next := decode_int(block, pos, 6)!
			pos = next
			mut name := ''
			if idx == 0 {
				name, pos = decode_string(block, pos)!
			} else {
				name = d.table.get(int(idx))!.name
			}
			value, next_pos := decode_string(block, pos)!
			pos = next_pos
			d.table.add(name, value)
			list_size += hpack_entry_size(name, value)
			if max_header_list_size > 0 && list_size > max_header_list_size {
				return error('hpack: decoded header list exceeds ${max_header_list_size} bytes')
			}
			out << HeaderField{
				name:  name
				value: value
			}
		} else if b & 0x20 != 0 {
			if !at_start {
				return error('hpack: dynamic table size update after a header field')
			}
			size, next := decode_int(block, pos, 5)!
			pos = next
			if int(size) > d.table.limit {
				return error('hpack: dynamic table size update ${size} exceeds ${d.table.limit}')
			}
			d.table.max_size = int(size)
			d.table.evict()
		} else {
			at_start = false
			idx, next := decode_int(block, pos, 4)!
			pos = next
			mut name := ''
			if idx == 0 {
				name, pos = decode_string(block, pos)!
			} else {
				name = d.table.get(int(idx))!.name
			}
			value, next_pos := decode_string(block, pos)!
			pos = next_pos
			list_size += hpack_entry_size(name, value)
			if max_header_list_size > 0 && list_size > max_header_list_size {
				return error('hpack: decoded header list exceeds ${max_header_list_size} bytes')
			}
			out << HeaderField{
				name:  name
				value: value
			}
		}
	}
}

// HpackEncoder encodes response header blocks on one HTTP/2 connection.
pub struct HpackEncoder {
mut:
	table               HpackTable
	pending_size_update bool
}

// new_hpack_encoder creates an encoder with the default 4096-byte table.
pub fn new_hpack_encoder() HpackEncoder {
	return HpackEncoder{
		table: new_hpack_table()
	}
}

// set_peer_max_table_size applies the peer's SETTINGS_HEADER_TABLE_SIZE. The
// next header block starts with a dynamic table size update.
pub fn (mut e HpackEncoder) set_peer_max_table_size(size int) {
	old := e.table.max_size
	e.table.limit = size
	e.table.max_size = size
	e.table.evict()
	if size != old {
		e.pending_size_update = true
	}
}

// encode appends the encoded representation of `headers` to `out`.
pub fn (mut e HpackEncoder) encode(headers []HeaderField, mut out []u8) ! {
	if e.pending_size_update {
		append_int(mut out, u64(e.table.max_size), 5, 0x20)
		e.pending_size_update = false
	}
	for h in headers {
		if h.name.len == 0 {
			return error('hpack: header name is empty')
		}
		idx := e.table.find_exact(h.name, h.value)
		if idx > 0 {
			append_int(mut out, u64(idx), 7, 0x80)
			continue
		}
		name_idx := e.table.find_name(h.name)
		size := hpack_entry_size(h.name, h.value)
		sensitive := h.name == 'authorization' || h.name == 'proxy-authorization'
			|| h.name == 'set-cookie' || h.name == 'cookie'
		if sensitive || size > e.table.max_size {
			append_int(mut out, u64(name_idx), 4, if sensitive { 0x10 } else { 0x00 })
			if name_idx == 0 {
				append_string(mut out, h.name)
			}
			append_string(mut out, h.value)
			continue
		}
		append_int(mut out, u64(name_idx), 6, 0x40)
		if name_idx == 0 {
			append_string(mut out, h.name)
		}
		append_string(mut out, h.value)
		e.table.add(h.name, h.value)
	}
}
