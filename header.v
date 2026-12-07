module vix

// Header parsing primitives: they work on raw bytes and know nothing about
// `Ctx`, so they can be tested without building a request.

// split_headers appends one `HeaderKV` per `Name: value` line of a raw header
// block. A trailing `\r` is dropped, leading spaces and tabs of the value are
// skipped, and a line without a colon or with an empty name is ignored. Keys and values are copied.
fn split_headers(raw []u8, mut out []HeaderKV) {
	mut i := 0
	for i < raw.len {
		mut end := i
		for end < raw.len && raw[end] != `\n` {
			end++
		}
		mut line_end := end
		if line_end > i && raw[line_end - 1] == `\r` {
			line_end--
		}
		if line_end > i {
			mut colon := i
			for colon < line_end && raw[colon] != `:` {
				colon++
			}
			if colon > i && colon < line_end {
				mut vstart := colon + 1
				for vstart < line_end && (raw[vstart] == ` ` || raw[vstart] == `\t`) {
					vstart++
				}
				out << HeaderKV{
					key:   raw[i..colon].bytestr()
					value: raw[vstart..line_end].bytestr()
				}
			}
		}
		i = end + 1
	}
}

// find_cookie returns the value of a cookie in a raw `Cookie` header value
// (`a=1; b=2`). Spaces around the name and the value are trimmed, the value is
// not percent-decoded, and the first match wins.
fn find_cookie(raw string, name string) ?string {
	mut i := 0
	for i < raw.len {
		start := i
		mut eq := -1
		for i < raw.len && raw[i] != `;` {
			if raw[i] == `=` && eq < 0 {
				eq = i
			}
			i++
		}
		key_end := if eq < 0 { i } else { eq }
		mut kstart := start
		for kstart < key_end && raw[kstart] == ` ` {
			kstart++
		}
		mut kend := key_end
		for kend > kstart && raw[kend - 1] == ` ` {
			kend--
		}
		if raw[kstart..kend] == name {
			if eq < 0 {
				return none
			}
			return raw[eq + 1..i].trim_space()
		}
		if i < raw.len {
			i++
		}
	}
	return none
}
