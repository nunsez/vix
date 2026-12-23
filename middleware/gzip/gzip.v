module gzip

import compress.gzip as std_gzip
import vix

// min_size is the smallest body the middleware compresses. Gzip framing and the
// header cost more than a small body saves, so a short answer is left as it is.
const min_size = 256

// new returns a middleware that compresses a text response with gzip when the
// client accepts gzip, and leaves the response alone otherwise.
//
// The middleware runs after the handler: it looks at the finished response,
// adds `Vary: Accept-Encoding` to an eligible body, and when `Accept-Encoding`
// allows gzip replaces the body with its compressed form and sets
// `Content-Encoding: gzip`. It compresses every eligible response on every
// request and keeps no copy, so a cached body is never served in place of the
// current one.
//
// A body shorter than 256 bytes is not compressed, because gzip would make it
// larger. Only a compressible content type (`text/*`, JSON, JavaScript, XML,
// SVG) is compressed: an already compressed or binary in-memory body (`Text` or
// `Bytes`) is left as it is. A response that already has a `Content-Encoding`, a
// non-memory body (`File` or `Stream`), or a status without a body (1xx, 204,
// 205, 304) is left untouched. The transport writes `Content-Length` from the body it receives,
// so the compressed length is framed without a second scan.
//
// Installed with `App.use`, the middleware covers every request; installed on a
// group, only the group's matched routes.
//
//	app := vix.new(&State{})
//	app.use(gzip.new())
//	app.group('/json', fn (mut g vix.Group) ! {
//		g.use(gzip.new())
//		g.get('/{count}', json_route(state))!
//	})!
pub fn new() vix.Middleware {
	return fn (next vix.Handler) vix.Handler {
		return fn [next] (mut c vix.Ctx) ! {
			next(mut c)!
			compress_response(mut c)!
		}
	}
}

// compress_response applies the middleware's rules to the finished response.
fn compress_response(mut c vix.Ctx) ! {
	status := c.resp.status
	if status < 200 || status == 204 || status == 205 || status == 304 {
		return
	}
	if has_nonempty_header(c.resp.headers, vix.HeaderName.content_encoding.str()) {
		return
	}
	body_len := match c.resp.body {
		vix.Text { c.resp.body.value.len }
		vix.Bytes { c.resp.body_buf.len }
		else { return }
	}
	if body_len < min_size || !response_content_type_is_compressible(c) {
		return
	}
	add_vary(mut c)!
	if !accepts_gzip(c.req.raw_header(vix.HeaderName.accept_encoding.str())) {
		return
	}
	raw := match c.resp.body {
		vix.Text { unsafe { c.resp.body.value.str.vbytes(c.resp.body.value.len) } }
		vix.Bytes { c.resp.body_buf }
		else { return }
	}
	compressed := std_gzip.compress(raw) or { return }
	c.resp.body_buf = compressed
	c.resp.body = vix.Bytes{}
	c.resp.set_header(.content_encoding, 'gzip')!
}

// response_content_type_is_compressible reports whether the content type the
// adapter will write is worth compressing. An explicit header wins over the
// builder's default, and both are inspected in place without copying.
fn response_content_type_is_compressible(c &vix.Ctx) bool {
	if value := header_value_bytes(c.resp.headers, vix.HeaderName.content_type.str()) {
		if value.len > 0 {
			return compressible(value)
		}
	}
	ct := c.resp.content_type
	if ct == '' {
		return false
	}
	return compressible(unsafe { ct.str.vbytes(ct.len) })
}

// compressible reports whether a media type is worth compressing. A binary or
// already compressed type would grow, and gzip would spend CPU for nothing.
fn compressible(content_type []u8) bool {
	return has_prefix_ci(content_type, 'text/')
		|| contains_ci(content_type, 'json') || contains_ci(content_type, 'javascript')
		|| contains_ci(content_type, 'xml') || contains_ci(content_type, 'svg')
}

// has_prefix_ci compares a byte slice prefix ignoring ASCII case without allocating.
fn has_prefix_ci(s []u8, lower_prefix string) bool {
	if s.len < lower_prefix.len {
		return false
	}
	for i in 0 .. lower_prefix.len {
		if lower_byte(s[i]) != lower_prefix[i] {
			return false
		}
	}
	return true
}

// contains_ci searches a byte slice for an ASCII-case-insensitive lowercase literal.
fn contains_ci(s []u8, lower_lit string) bool {
	if lower_lit.len > s.len {
		return false
	}
	for i in 0 .. s.len - lower_lit.len + 1 {
		mut ok := true
		for k in 0 .. lower_lit.len {
			if lower_byte(s[i + k]) != lower_lit[k] {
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

@[inline]
fn lower_byte(ch u8) u8 {
	if ch >= `A` && ch <= `Z` {
		return ch + 32
	}
	return ch
}

// add_vary adds `Accept-Encoding` to `Vary` unless the response already names
// it. A response that can be compressed varies by the request header even when
// this request did not accept gzip, so a cache does not hand it to a client
// that does. The existing header block is scanned in place, so the check
// allocates nothing.
fn add_vary(mut c vix.Ctx) ! {
	if vary_allows_encoding(c.resp.headers) {
		return
	}
	c.resp.append_header(.vary, 'Accept-Encoding')!
}

// vary_allows_encoding reports whether a Vary header already names `*` or
// `Accept-Encoding`, splitting comma-separated values in place.
fn vary_allows_encoding(headers []u8) bool {
	name := vix.HeaderName.vary.str()
	mut at := 0
	for at < headers.len {
		end := header_line_end(headers, at)
		if header_name_matches(headers, at, end, name) {
			value := headers[at + name.len + 1..end]
			mut i := 0
			for {
				mut stop := i
				for stop < value.len && value[stop] != `,` {
					stop++
				}
				token := trim_space_bytes(value[i..stop])
				if token.len == 1 && token[0] == `*` {
					return true
				}
				if token.len == 'accept-encoding'.len
					&& bytes_equal_ci(token, 0, 'accept-encoding') {
					return true
				}
				if stop >= value.len {
					break
				}
				i = stop + 1
			}
		}
		at = end + 2
	}
	return false
}

// has_nonempty_header reports whether a response header exists with a non-empty
// trimmed value, matching `Response.header(name) != ''` without allocating.
fn has_nonempty_header(headers []u8, name string) bool {
	value := header_value_bytes(headers, name) or { return false }
	return value.len > 0
}

// header_value_bytes returns the first value of `name` in a raw response header
// block, trimmed, as a slice into the block.
fn header_value_bytes(headers []u8, name string) ?[]u8 {
	mut at := 0
	for at < headers.len {
		end := header_line_end(headers, at)
		if header_name_matches(headers, at, end, name) {
			return trim_space_bytes(headers[at + name.len + 1..end])
		}
		at = end + 2
	}
	return none
}

// header_line_end returns the offset of the CR that ends the header line at `at`.
fn header_line_end(headers []u8, at int) int {
	mut end := at
	for end + 1 < headers.len {
		if headers[end] == `\r` && headers[end + 1] == `\n` {
			return end
		}
		end++
	}
	return headers.len
}

// header_name_matches reports whether headers[at..end] names `name`,
// case-insensitively and followed by a colon.
fn header_name_matches(headers []u8, at int, end int, name string) bool {
	if end - at < name.len + 1 || headers[at + name.len] != `:` {
		return false
	}
	for i in 0 .. name.len {
		c := headers[at + i]
		lowered := if c >= `A` && c <= `Z` { c + 32 } else { c }
		n := if name[i] >= `A` && name[i] <= `Z` { name[i] + 32 } else { name[i] }
		if lowered != n {
			return false
		}
	}
	return true
}

// trim_space_bytes strips the bytes V's `trim_space` strips, as a slice.
fn trim_space_bytes(raw []u8) []u8 {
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

@[inline]
fn is_trim_space(c u8) bool {
	return c == ` ` || (c >= `\t` && c <= `\r`)
}

// accepts_gzip reports whether an `Accept-Encoding` header allows gzip. It
// honours the q-values: an explicit `gzip;q=0` refuses gzip even when `*` is
// accepted, and `*` grants it when gzip is not named. `x-gzip` is the legacy
// alias RFC 9110 treats as gzip. The header is parsed as bytes, so a request
// that does not accept compression allocates nothing.
fn accepts_gzip(header []u8) bool {
	mut i := 0
	mut star := false
	for i < header.len {
		for i < header.len && (header[i] == ` ` || header[i] == `\t` || header[i] == `,`) {
			i++
		}
		if i >= header.len {
			break
		}
		start := i
		for i < header.len && header[i] != `,` && header[i] != `;` && header[i] != ` `
			&& header[i] != `\t` {
			i++
		}
		end := i
		mut q_zero := false
		for i < header.len && header[i] != `,` {
			if header[i] == `;` {
				i++
				for i < header.len && (header[i] == ` ` || header[i] == `\t`) {
					i++
				}
				if i < header.len && (header[i] == `q` || header[i] == `Q`) {
					mut j := i + 1
					for j < header.len && (header[j] == ` ` || header[j] == `\t`) {
						j++
					}
					if j < header.len && header[j] == `=` {
						j++
						for j < header.len && (header[j] == ` ` || header[j] == `\t`) {
							j++
						}
						qs := j
						for j < header.len && header[j] != `,` && header[j] != `;` && header[j] != ` `
							&& header[j] != `\t` {
							j++
						}
						q_zero = is_q_zero(header, qs, j)
						i = j
						continue
					}
				}
				for i < header.len && header[i] != `,` && header[i] != `;` && header[i] != ` `
					&& header[i] != `\t` {
					i++
				}
				continue
			}
			i++
		}
		if (end - start == 4 && bytes_equal_ci(header, start, 'gzip'))
			|| (end - start == 6 && bytes_equal_ci(header, start, 'x-gzip')) {
			return !q_zero
		}
		if end - start == 1 && header[start] == `*` {
			star = !q_zero
		}
	}
	return star
}

// bytes_equal_ci compares header[start..start + lower_lit.len] with a lowercase
// literal, ignoring ASCII case.
fn bytes_equal_ci(header []u8, start int, lower_lit string) bool {
	if start + lower_lit.len > header.len {
		return false
	}
	for k in 0 .. lower_lit.len {
		if lower_byte(header[start + k]) != lower_lit[k] {
			return false
		}
	}
	return true
}

// is_q_zero matches "0", "0.", "0.0", "0.00" and "0.000": only an exact zero
// refuses the coding, while any other valid q-value accepts it.
fn is_q_zero(v []u8, s int, e int) bool {
	if e <= s || v[s] != `0` {
		return false
	}
	for k in s + 1 .. e {
		if k == s + 1 {
			if v[k] != `.` {
				return false
			}
		} else if v[k] != `0` {
			return false
		}
	}
	return true
}
