module vix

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
// to a space. It reads borrowed adapter bytes without copying them first and
// returns an owned string; the canonical implementation lives in `vix.url`.
fn percent_decode(data &u8, len int, plus_is_space bool) string {
	if len <= 0 {
		return ''
	}
	return url.percent_decode(unsafe { data.vstring_with_len(len) }, plus_is_space)
}

// parse_int_bytes parses a strict signed decimal integer from borrowed bytes.
// The canonical implementation lives in `vix.url`.
fn parse_int_bytes(data &u8, len int, bits int, decode_escapes bool, plus_is_space bool) ?i64 {
	if len <= 0 {
		return none
	}
	return url.parse_int(unsafe { data.vstring_with_len(len) }, bits, decode_escapes, plus_is_space)
}

// parse_uint_bytes parses a strict unsigned decimal integer from borrowed bytes.
// The canonical implementation lives in `vix.url`.
fn parse_uint_bytes(data &u8, len int, bits int, decode_escapes bool, plus_is_space bool) ?u64 {
	if len <= 0 {
		return none
	}
	return url.parse_uint(unsafe { data.vstring_with_len(len) }, bits, decode_escapes, plus_is_space)
}

// parse_float_bytes parses a strict finite decimal float from borrowed bytes.
// The canonical implementation lives in `vix.url`.
fn parse_float_bytes(data &u8, len int, bits int, decode_escapes bool, plus_is_space bool) ?f64 {
	if len <= 0 {
		return none
	}
	return url.parse_float(unsafe { data.vstring_with_len(len) }, bits, decode_escapes, plus_is_space)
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
