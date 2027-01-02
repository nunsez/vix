module http

import strings
import vix.internal.bytes

// header_line_end returns the offset of the CR of the CRLF line that starts at
// `at`. A line without CRLF is read to the end of `buf`.
@[direct_array_access]
pub fn header_line_end(buf []u8, at int) int {
	mut e := at
	for e + 1 < buf.len {
		if buf[e] == `\r` && buf[e + 1] == `\n` {
			return e
		}
		e++
	}
	return buf.len
}

// header_name_matches reports whether the line `buf[at..end]` names `name`,
// compared case-insensitively and followed by a colon.
@[direct_array_access]
pub fn header_name_matches(buf []u8, at int, end int, name string) bool {
	if end - at < name.len + 1 || buf[at + name.len] != `:` {
		return false
	}
	return bytes.equal_fold(buf[at..at + name.len], name)
}

// header_value returns the first value of `name` in a raw response header block,
// trimmed, as a slice into the block.
@[direct_array_access]
pub fn header_value(block []u8, name string) ?[]u8 {
	mut at := 0
	for at < block.len {
		end := header_line_end(block, at)
		if header_name_matches(block, at, end, name) {
			return bytes.trim_space(block[at + name.len + 1..end])
		}
		at = end + 2
	}
	return none
}

// has_header reports whether a raw response header block carries `name`,
// compared case-insensitively.
@[direct_array_access]
pub fn has_header(block []u8, name string) bool {
	mut at := 0
	for at < block.len {
		end := header_line_end(block, at)
		if header_name_matches(block, at, end, name) {
			return true
		}
		at = end + 2
	}
	return false
}

// media_is reports whether a `Content-Type` value names `media`, comparing up to
// `;`, ignoring ASCII case and trailing optional whitespace.
pub fn media_is(content_type string, media string) bool {
	mut end := content_type.len
	semi := content_type.index_u8(`;`)
	if semi >= 0 {
		end = semi
	}
	for end > 0 && bytes.is_ows(content_type[end - 1]) {
		end--
	}
	return end == media.len && strings.equal_fold(content_type[..end], media)
}

// is_token reports whether `s` is non-empty and consists of RFC 9110 token
// characters, which are the characters of an HTTP field or cookie name.
pub fn is_token(s string) bool {
	if s == '' {
		return false
	}
	for ch in s {
		if !is_token_char(ch) {
			return false
		}
	}
	return true
}

@[inline]
fn is_token_char(ch u8) bool {
	return (ch >= `0` && ch <= `9`) || (ch >= `A` && ch <= `Z`)
		|| (ch >= `a` && ch <= `z`) || ch == 33 || ch == 35 || ch == 36 || ch == 37
		|| ch == 38 || ch == 39 || ch == 42 || ch == 43 || ch == 45 || ch == 46
		|| ch == 94 || ch == 95 || ch == 96 || ch == 124 || ch == 126
}
