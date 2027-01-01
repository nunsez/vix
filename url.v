module vix

import math
import strconv
import vix.url

// This file holds the URL-level primitives used by the request accessors:
// percent-decoding and the allocation-free query scan. They read borrowed adapter
// bytes through a pointer, so they stay private; the pure helpers a caller can
// share live in `vix.url`.

// key_eq_ptr compares `len` raw, still percent-encoded key bytes against a plain
// name, decoding %XX on the fly. It allocates nothing. A malformed escape is
// compared literally, so such a key stays reachable.
@[direct_array_access]
fn key_eq_ptr(data &u8, len int, name string, plus_is_space bool) bool {
	mut i := 0
	mut j := 0
	for i < len {
		mut b := unsafe { data[i] }
		if b == `%` && i + 2 < len {
			h := url.hex_val(unsafe { data[i + 1] })
			l := url.hex_val(unsafe { data[i + 2] })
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

// key_eq is the slice form of `key_eq_ptr`.
fn key_eq(raw []u8, name string, plus_is_space bool) bool {
	return key_eq_ptr(raw.data, raw.len, name, plus_is_space)
}

// percent_decode decodes percent escapes and, when `plus_is_space` is set, `+`
// to a space. It reads `len` bytes from `data`, which is either an adapter
// slice or the bytes of a string, so neither caller copies the value before
// decoding it. A value without escapes is copied once; a value with escapes is
// decoded into one buffer. A malformed escape stays literal, so no byte is ever
// lost. `data` is not retained and the result never aliases it.
fn percent_decode(data &u8, len int, plus_is_space bool) string {
	if len <= 0 {
		return ''
	}
	mut escaped := false
	unsafe {
		for i in 0 .. len {
			b := data[i]
			if b == `%` || (plus_is_space && b == `+`) {
				escaped = true
				break
			}
		}
	}
	if !escaped {
		return unsafe { data.vstring_with_len(len) }.clone()
	}
	buf := unsafe { malloc_noscan(len + 1) }
	mut n := 0
	mut i := 0
	for i < len {
		b := unsafe { data[i] }
		if b == `%` && i + 2 < len {
			h := url.hex_val(unsafe { data[i + 1] })
			l := url.hex_val(unsafe { data[i + 2] })
			if h != 255 && l != 255 {
				unsafe {
					buf[n] = h << 4 | l
				}
				n++
				i += 3
				continue
			}
		}
		unsafe {
			buf[n] = if plus_is_space && b == `+` { ` ` } else { b }
		}
		n++
		i++
	}
	unsafe {
		buf[n] = 0
		return tos(buf, n)
	}
}

// parse_int_bytes parses a strict signed decimal integer from bytes. With
// decode_escapes it decodes percent escapes on the fly; plus_is_space also turns
// `+` into a space (query form decoding). It accepts the decimal syntax of
// strconv.parse_int(decoded, 10, bits) and rejects missing digits, trailing
// bytes, underscores and signed overflow; it allocates nothing.
fn parse_int_bytes(data &u8, len int, bits int, decode_escapes bool, plus_is_space bool) ?i64 {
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
		mut b := unsafe { data[i] }
		if decode_escapes && b == `%` && i + 2 < len {
			h := url.hex_val(unsafe { data[i + 1] })
			l := url.hex_val(unsafe { data[i + 2] })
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

// parse_uint_bytes parses a strict unsigned decimal integer from bytes with the
// same on-the-fly decoding as parse_int_bytes. Signs, underscores, missing
// digits, trailing bytes and overflow are rejected; it allocates nothing.
fn parse_uint_bytes(data &u8, len int, bits int, decode_escapes bool, plus_is_space bool) ?u64 {
	if len <= 0 {
		return none
	}
	max_val := if bits == 64 { max_u64 } else { (u64(1) << u64(bits)) - 1 }
	mut mag := u64(0)
	mut digits := 0
	mut i := 0
	for i < len {
		mut b := unsafe { data[i] }
		if decode_escapes && b == `%` && i + 2 < len {
			h := url.hex_val(unsafe { data[i + 1] })
			l := url.hex_val(unsafe { data[i + 2] })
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

// parse_float_string parses an already decoded strict finite decimal float
// with strconv.atof64. It rejects underscores, NaN/Infinity and, when bits is
// 32, values outside the f32 range.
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

// parse_float_bytes parses a strict float from raw bytes, decoding escapes on
// the fly when requested. The common no-escape path borrows the raw bytes and
// the short escaped path decodes into a stack buffer, so neither allocates.
fn parse_float_bytes(data &u8, len int, bits int, decode_escapes bool, plus_is_space bool) ?f64 {
	if len <= 0 {
		return none
	}
	mut escaped := false
	if decode_escapes {
		unsafe {
			for i in 0 .. len {
				b := data[i]
				if b == `%` || (plus_is_space && b == `+`) {
					escaped = true
					break
				}
			}
		}
	}
	if !escaped {
		return parse_float_string(unsafe { data.vstring_with_len(len) }, bits)
	}
	if len > 128 {
		return parse_float_string(percent_decode(data, len, plus_is_space), bits)
	}
	mut buf := [128]u8{}
	mut n := 0
	mut i := 0
	for i < len {
		b := unsafe { data[i] }
		if b == `%` && i + 2 < len {
			h := url.hex_val(unsafe { data[i + 1] })
			l := url.hex_val(unsafe { data[i + 2] })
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

// find_query_value returns the raw, still percent-encoded value of the first
// pair whose key matches `name`. The returned slice points into `raw`, so it is
// valid only as long as `raw` is. The scan allocates nothing.
@[direct_array_access]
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

// safe_return_to returns `raw` when it is a local path a redirect may target,
// and none otherwise. It is the `Location` guard: a redirect that returns the
// user to where they came from must not leave the host.
//
// `raw` is a decoded value, the form `Request.query` and `Form.value` return. A
// value that is not local is refused, never rewritten, so a caller decides what
// to do instead:
//
//	return_to := vix.safe_return_to(c.req.query('return_to')) or { '/dashboard' }
//	c.resp.redirect(return_to)!
pub fn safe_return_to(raw string) ?string {
	return url.local_path(raw)
}
