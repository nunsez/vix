module vix

import vix.url

// This file holds the URL-level primitives used by the request accessors:
// percent-decoding and the allocation-free query scan. They read borrowed adapter
// bytes through a pointer, so they stay private; the pure helpers a caller can
// share live in `vix.url`.

// key_eq compares a raw, still percent-encoded key against a plain name,
// decoding %XX on the fly. It allocates nothing. A malformed escape is compared
// literally, so such a key stays reachable.
fn key_eq(raw []u8, name string, plus_is_space bool) bool {
	mut i := 0
	mut j := 0
	for i < raw.len {
		mut b := raw[i]
		if b == `%` && i + 2 < raw.len {
			h := url.hex_val(raw[i + 1])
			l := url.hex_val(raw[i + 2])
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
