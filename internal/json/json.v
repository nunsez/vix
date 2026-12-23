module json

// append_hex_byte writes the lowercase hexadecimal spelling of one byte as two
// digits.
@[inline]
fn append_hex_byte(mut out []u8, n u8) {
	out << if n < 10 { u8(`0`) + n } else { u8(`a`) - 10 + n }
}

// append_string writes s as a JSON string literal, escaping quotes, backslashes
// and control bytes. It writes into out directly, without an intermediate
// string or allocation.
@[direct_array_access]
pub fn append_string(mut out []u8, s string) {
	out << u8(`"`)
	bytes := unsafe { s.str.vbytes(s.len) }
	mut run := 0
	mut i := 0
	for i < bytes.len {
		b := bytes[i]
		if b != `"` && b != `\\` && b >= 0x20 {
			i++
			continue
		}
		if i > run {
			unsafe { out.push_many(&u8(bytes.data) + run, i - run) }
		}
		out << u8(`\\`)
		match b {
			`"` { out << u8(`"`) }
			`\\` { out << u8(`\\`) }
			`\n` { out << u8(`n`) }
			`\r` { out << u8(`r`) }
			`\t` { out << u8(`t`) }
			0x08 { out << u8(`b`) }
			0x0c { out << u8(`f`) }
			else {
				out << u8(`u`)
				out << u8(`0`)
				out << u8(`0`)
				append_hex_byte(mut out, b >> 4)
				append_hex_byte(mut out, b & 0x0f)
			}
		}
		i++
		run = i
	}
	if run < bytes.len {
		unsafe { out.push_many(&u8(bytes.data) + run, bytes.len - run) }
	}
	out << u8(`"`)
}
