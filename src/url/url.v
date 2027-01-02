module url

import math
import strconv

// URL primitives shared by the framework: the value of a hexadecimal digit, a
// strict path decoder and a path-segment encoder. They are pure functions over
// `string` and `[]u8` and know nothing about `Ctx`, HTTP or the adapter, so a middleware
// or an application can use them without importing the framework's internals.

// percent_decode decodes percent escapes and, when `plus_is_space` is set, `+`
// to a space. A malformed escape stays literal, so no byte is lost. The result
// never aliases `raw`; a value without escapes is copied once.
pub fn percent_decode(raw string, plus_is_space bool) string {
	if raw == '' {
		return ''
	}
	mut escaped := false
	for i in 0 .. raw.len {
		b := raw[i]
		if b == `%` || (plus_is_space && b == `+`) {
			escaped = true
			break
		}
	}
	if !escaped {
		return raw.clone()
	}
	mut out := []u8{cap: raw.len}
	mut i := 0
	for i < raw.len {
		b := raw[i]
		if b == `%` && i + 2 < raw.len {
			high := hex_val(raw[i + 1])
			low := hex_val(raw[i + 2])
			if high != 255 && low != 255 {
				out << (high << 4 | low)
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

// parse_query parses an `application/x-www-form-urlencoded` query or form body
// into a map of decoded names to every decoded value in wire order. Empty names
// are skipped; a pair without `=` has an empty value.
pub fn parse_query(raw string) map[string][]string {
	mut out := map[string][]string{}
	mut start := 0
	for i := 0; i <= raw.len; i++ {
		if i < raw.len && raw[i] != `&` {
			continue
		}
		if i > start {
			pair := raw[start..i]
			eq := pair.index_u8(`=`)
			name := if eq < 0 {
				percent_decode(pair, true)
			} else {
				percent_decode(pair[..eq], true)
			}
			value := if eq < 0 { '' } else { percent_decode(pair[eq + 1..], true) }
			if name != '' {
				mut values := out[name] or { []string{} }
				values << value
				out[name] = values
			}
		}
		start = i + 1
	}
	return out
}

// parse_int parses a strict signed decimal integer of at most `bits` bits. With
// `decode_escapes` it decodes percent escapes on the fly; `plus_is_space` also
// turns `+` into a space (query form decoding). Missing digits, trailing bytes,
// underscores and signed overflow are rejected; it allocates nothing.
@[direct_array_access]
pub fn parse_int(raw string, bits int, decode_escapes bool, plus_is_space bool) ?i64 {
	len := raw.len
	if len <= 0 {
		return none
	}
	cutoff := u64(1) << u64(bits - 1)
	mut limit := cutoff - 1
	mut neg := false
	mut started := false
	mut digits := 0
	mut mag := u64(0)
	mut i := 0
	for i < len {
		mut b := raw[i]
		if decode_escapes && b == `%` && i + 2 < len {
			h := hex_val(raw[i + 1])
			l := hex_val(raw[i + 2])
			if h != 255 && l != 255 {
				b = h << 4 | l
				i += 3
			} else {
				i++
			}
		} else {
			i++
			if plus_is_space && b == `+` {
				b = ` `
			}
		}
		if !started {
			started = true
			if b == `+` {
				continue
			}
			if b == `-` {
				neg = true
				limit = cutoff
				continue
			}
		}
		if b < `0` || b > `9` {
			return none
		}
		d := u64(b - `0`)
		if mag > limit / 10 || (mag == limit / 10 && d > limit % 10) {
			return none
		}
		mag = mag * 10 + d
		digits++
	}
	if digits == 0 {
		return none
	}
	if neg {
		if mag == cutoff {
			return -i64(mag - 1) - 1
		}
		return -i64(mag)
	}
	return i64(mag)
}

// parse_uint parses a strict unsigned decimal integer of at most `bits` bits
// with the same on-the-fly decoding as `parse_int`. Signs, underscores, missing
// digits, trailing bytes and overflow are rejected; it allocates nothing.
@[direct_array_access]
pub fn parse_uint(raw string, bits int, decode_escapes bool, plus_is_space bool) ?u64 {
	len := raw.len
	if len <= 0 {
		return none
	}
	max_val := if bits == 64 { max_u64 } else { (u64(1) << u64(bits)) - 1 }
	mut mag := u64(0)
	mut digits := 0
	mut i := 0
	for i < len {
		mut b := raw[i]
		if decode_escapes && b == `%` && i + 2 < len {
			h := hex_val(raw[i + 1])
			l := hex_val(raw[i + 2])
			if h != 255 && l != 255 {
				b = h << 4 | l
				i += 3
			} else {
				i++
			}
		} else {
			i++
			if plus_is_space && b == `+` {
				b = ` `
			}
		}
		if b < `0` || b > `9` {
			return none
		}
		d := u64(b - `0`)
		if mag > (max_val - d) / 10 {
			return none
		}
		mag = mag * 10 + d
		digits++
	}
	if digits == 0 {
		return none
	}
	return mag
}

// parse_float_string parses an already decoded strict finite decimal float with
// strconv.atof64. It rejects underscores, NaN/Infinity and, when bits is 32,
// values outside the f32 range.
fn parse_float_string(s string, bits int) ?f64 {
	if s.contains_u8(`_`) {
		return none
	}
	v := strconv.atof64(s) or { return none }
	if !math.is_finite(v) {
		return none
	}
	if bits == 64 {
		return v
	}
	if v > f64(math.max_f32) || v < -f64(math.max_f32) {
		return none
	}
	return f64(f32(v))
}

// parse_float parses a strict finite decimal float from raw text, decoding
// escapes on the fly when requested. The common no-escape path borrows the
// input and the short escaped path decodes into a stack buffer, so neither
// allocates.
@[direct_array_access]
pub fn parse_float(raw string, bits int, decode_escapes bool, plus_is_space bool) ?f64 {
	len := raw.len
	if len <= 0 {
		return none
	}
	mut escaped := false
	if decode_escapes {
		for i in 0 .. len {
			b := raw[i]
			if b == `%` || (plus_is_space && b == `+`) {
				escaped = true
				break
			}
		}
	}
	if !escaped {
		return parse_float_string(raw, bits)
	}
	if len > 128 {
		return parse_float_string(percent_decode(raw, plus_is_space), bits)
	}
	mut buf := [128]u8{}
	mut n := 0
	mut i := 0
	for i < len {
		b := raw[i]
		if b == `%` && i + 2 < len {
			h := hex_val(raw[i + 1])
			l := hex_val(raw[i + 2])
			if h != 255 && l != 255 {
				buf[n] = h << 4 | l
				n++
				i += 3
				continue
			}
		}
		buf[n] = if plus_is_space && b == `+` { ` ` } else { b }
		n++
		i++
	}
	return parse_float_string(unsafe { tos(&buf[0], n) }, bits)
}

// hex_val returns the value of the hexadecimal digit `c`, or `255` when `c` is
// not one. `255` is the sentinel because no digit decodes to it, so a caller
// compares instead of unwrapping an option in a per-byte loop.
pub fn hex_val(c u8) u8 {
	return match c {
		`0`...`9` { c - `0` }
		`a`...`f` { c - `a` + 10 }
		`A`...`F` { c - `A` + 10 }
		else { u8(255) }
	}
}

// hex_char returns the uppercase hexadecimal character for the low nibble of `n`.
// Uppercase is what RFC 3986 prefers for a percent escape.
fn hex_char(n u8) u8 {
	return if n < 10 { `0` + n } else { `A` + n - 10 }
}

// percent_decode_path decodes the percent escapes of a request path. A `+` stays
// a `+`, because a path is not a query string, and a malformed escape is refused
// instead of kept literal: a path is a filesystem or routing input, and a
// half-decoded one is more dangerous than a rejected one. A path without escapes
// is returned as it is, without a copy.
pub fn percent_decode_path(raw string) ?string {
	if !raw.contains('%') {
		return raw
	}
	mut out := []u8{cap: raw.len}
	mut i := 0
	for i < raw.len {
		b := raw[i]
		if b != `%` {
			out << b
			i++
			continue
		}
		if i + 2 >= raw.len {
			return none
		}
		high := hex_val(raw[i + 1])
		low := hex_val(raw[i + 2])
		if high == 255 || low == 255 {
			return none
		}
		out << (high << 4 | low)
		i += 3
	}
	return out.bytestr()
}

// local_path returns `raw` when it is a local path a redirect may target, and
// none otherwise. `raw` is a decoded value, the form `Request.query` and
// `Form.value` return; it is not decoded again. The check is the one a browser
// applies when it resolves a `Location`: the value must start with a single `/`
// and must not carry a backslash or a control byte. A backslash is a `/` for a
// special scheme, so `/\host` is a scheme-relative redirect, and a leading
// control byte or space is stripped before the value is parsed, so `" //host"`
// is one too. A space inside the value is kept, because a decoded query may
// contain one.
//
//	target := url.local_path(c.req.query('return_to')) or { '/dashboard' }
pub fn local_path(raw string) ?string {
	if raw == '' || raw[0] != `/` {
		return none
	}
	if raw.len > 1 && raw[1] == `/` {
		return none
	}
	for i in 0 .. raw.len {
		b := raw[i]
		if b < 0x20 || b == 0x7f || b == `\\` {
			return none
		}
	}
	return raw
}

// append_url_encoded appends `value` percent-encoded, leaving only the characters
// RFC 3986 calls unreserved. `keep_slash` leaves `/` literal, which is what a
// wildcard route value needs to span several segments.
pub fn append_url_encoded(mut buf []u8, value string, keep_slash bool) {
	for i in 0 .. value.len {
		b := value[i]
		if is_unreserved(b) || (keep_slash && b == `/`) {
			buf << b
			continue
		}
		buf << `%`
		buf << hex_char(b >> 4)
		buf << hex_char(b & 0x0f)
	}
}

// is_unreserved reports whether `b` may appear literally in a path segment.
fn is_unreserved(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`)
		|| b == `-` || b == `.` || b == `_` || b == `~`
}
