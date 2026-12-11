module url

// URL primitives shared by the framework: the value of a hexadecimal digit, a
// strict path decoder and a path-segment encoder. They are pure functions over
// `string` and `[]u8` and know nothing about `Ctx`, HTTP or the adapter, so a middleware
// or an application can use them without importing the framework's internals.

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
	if raw.len == 0 || raw[0] != `/` {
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
