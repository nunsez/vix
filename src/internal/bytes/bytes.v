module bytes

// lower folds one ASCII uppercase byte to lower case and leaves every other byte
// unchanged.
@[inline]
pub fn lower(ch u8) u8 {
	if ch >= `A` && ch <= `Z` {
		return ch + 32
	}
	return ch
}

// is_ows reports whether `b` is optional whitespace in an HTTP header value:
// a space or a tab.
@[inline]
pub fn is_ows(b u8) bool {
	return b == ` ` || b == `\t`
}

// is_trim_space reports whether `b` is one of the bytes V's `trim_space` strips.
@[inline]
pub fn is_trim_space(b u8) bool {
	return b == ` ` || (b >= `\t` && b <= `\r`)
}

// trim_ows returns `raw` without the leading and trailing optional whitespace.
// The result is a view into `raw`.
pub fn trim_ows(raw []u8) []u8 {
	mut start := 0
	mut end := raw.len
	for start < end && is_ows(raw[start]) {
		start++
	}
	for end > start && is_ows(raw[end - 1]) {
		end--
	}
	return raw[start..end]
}

// trim_space returns `raw` without the leading and trailing bytes V's
// `trim_space` strips. The result is a view into `raw`.
pub fn trim_space(raw []u8) []u8 {
	mut start := 0
	mut end := raw.len
	for start < end && is_trim_space(raw[start]) {
		start++
	}
	for end > start && is_trim_space(raw[end - 1]) {
		end--
	}
	return raw[start..end]
}

// equal_fold compares raw bytes with a string, ignoring ASCII case.
pub fn equal_fold(raw []u8, s string) bool {
	if raw.len != s.len {
		return false
	}
	for i in 0 .. raw.len {
		if lower(raw[i]) != lower(s[i]) {
			return false
		}
	}
	return true
}

// equal compares raw bytes with a string byte for byte.
pub fn equal(raw []u8, s string) bool {
	if raw.len != s.len {
		return false
	}
	for i in 0 .. raw.len {
		if raw[i] != s[i] {
			return false
		}
	}
	return true
}

// has_prefix_fold reports whether `raw` starts with `prefix`, ignoring ASCII case.
pub fn has_prefix_fold(raw []u8, prefix string) bool {
	if raw.len < prefix.len {
		return false
	}
	for i in 0 .. prefix.len {
		if lower(raw[i]) != lower(prefix[i]) {
			return false
		}
	}
	return true
}

// contains_fold reports whether `raw` contains `needle`, ignoring ASCII case.
@[direct_array_access]
pub fn contains_fold(raw []u8, needle string) bool {
	if needle.len > raw.len {
		return false
	}
	for i in 0 .. raw.len - needle.len + 1 {
		mut ok := true
		for k in 0 .. needle.len {
			if lower(raw[i + k]) != lower(needle[k]) {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

// has_line_break reports whether `s` contains a carriage return or a line feed.
pub fn has_line_break(s string) bool {
	for i in 0 .. s.len {
		if s[i] == `\r` || s[i] == `\n` {
			return true
		}
	}
	return false
}

// append_hex_lower appends the lowercase hexadecimal spelling of `n` without
// leading zeros to `out`.
pub fn append_hex_lower(mut out []u8, n int) {
	mut digits := [16]u8{}
	mut i := digits.len
	mut value := n
	for value > 0 {
		i--
		digit := u8(value & 0xf)
		digits[i] = if digit < 10 { digit + `0` } else { digit + (`a` - 10) }
		value >>= 4
	}
	if i == digits.len {
		out << `0`
		return
	}
	unsafe { out.push_many(&digits[i], digits.len - i) }
}

// push_string appends the bytes of s to out without an intermediate copy or
// allocation.
@[inline]
pub fn push_string(mut out []u8, s string) {
	unsafe { out.push_many(s.str, s.len) }
}

// append_i64 writes the decimal form of n into out without an intermediate
// string or allocation. It handles the i64 minimum without negating it.
pub fn append_i64(mut out []u8, n i64) {
	mut mag := u64(0)
	if n < 0 {
		out << u8(`-`)
		mag = u64(-(n + 1)) + 1
	} else {
		mag = u64(n)
	}
	if mag == 0 {
		out << u8(`0`)
		return
	}
	mut buf := [20]u8{}
	mut i := 20
	for mag > 0 {
		i--
		buf[i] = u8(int(`0`) + int(mag % 10))
		mag /= 10
	}
	for j in i .. 20 {
		out << buf[j]
	}
}
