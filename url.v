module vix

// This file holds the URL-level primitives used by the request accessors:
// percent-decoding and the allocation-free query scan. They are pure functions
// over `[]u8` and know nothing about `Ctx` or HTTP.

fn hex_val(c u8) u8 {
	return match c {
		`0`...`9` { c - `0` }
		`a`...`f` { c - `a` + 10 }
		`A`...`F` { c - `A` + 10 }
		else { u8(255) }
	}
}

// key_eq compares a raw, still percent-encoded key against a plain name,
// decoding %XX on the fly. It allocates nothing. A malformed escape is compared
// literally, so such a key stays reachable.
fn key_eq(raw []u8, name string, plus_is_space bool) bool {
	mut i := 0
	mut j := 0
	for i < raw.len {
		mut b := raw[i]
		if b == `%` && i + 2 < raw.len {
			h := hex_val(raw[i + 1])
			l := hex_val(raw[i + 2])
			if h != 255 && l != 255 {
				b = h << 4 | l
				i += 3
			} else {
				i++
			}
		} else {
			if plus_is_space && b == `+` {
				b = ` `
			}
			i++
		}
		if j >= name.len || name[j] != b {
			return false
		}
		j++
	}
	return j == name.len
}

// percent_decode decodes percent escapes and, when `plus_is_space` is set, `+`
// to a space. A value without escapes is copied as is, without a builder. A
// malformed escape stays literal, so no byte is ever lost.
fn percent_decode(raw []u8, plus_is_space bool) string {
	mut escaped := false
	for b in raw {
		if b == `%` || (plus_is_space && b == `+`) {
			escaped = true
			break
		}
	}
	if !escaped {
		return raw.bytestr()
	}
	mut out := []u8{cap: raw.len}
	mut i := 0
	for i < raw.len {
		b := raw[i]
		if b == `%` && i + 2 < raw.len {
			h := hex_val(raw[i + 1])
			l := hex_val(raw[i + 2])
			if h != 255 && l != 255 {
				out << h << 4 | l
				i += 3
				continue
			}
		}
		if plus_is_space && b == `+` {
			out << ` `
		} else {
			out << b
		}
		i++
	}
	return out.bytestr()
}

// find_query_value returns the raw, still percent-encoded value of the first
// pair whose key matches `name`. The returned slice points into `raw`, so it is
// valid only as long as `raw` is. The scan allocates nothing.
fn find_query_value(raw []u8, name string) ?[]u8 {
	mut i := 0
	for i < raw.len {
		start := i
		mut eq := -1
		for i < raw.len && raw[i] != `&` {
			if raw[i] == `=` && eq < 0 {
				eq = i
			}
			i++
		}
		key_end := if eq < 0 { i } else { eq }
		if key_eq(raw[start..key_end], name, true) {
			if eq < 0 {
				return none
			}
			return raw[eq + 1..i]
		}
		if i < raw.len {
			i++
		}
	}
	return none
}
