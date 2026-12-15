module gzip

import compress.gzip as std_gzip
import strings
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
	if c.resp.header(.content_encoding) != '' {
		return
	}
	body_len := match c.resp.body {
		vix.Text { c.resp.body.value.len }
		vix.Bytes { c.resp.body_buf.len }
		else { return }
	}
	if body_len < min_size || !compressible(response_content_type(c)) {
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

// response_content_type is the type the adapter will write: an explicit header
// wins over the builder's default.
fn response_content_type(c &vix.Ctx) string {
	ct := c.resp.header(.content_type)
	if ct != '' {
		return ct
	}
	return c.resp.content_type
}

// compressible reports whether a media type is worth compressing. A binary or
// already compressed type would grow, and gzip would spend CPU for nothing.
fn compressible(content_type string) bool {
	return has_prefix_ci(content_type, 'text/')
		|| contains_ci(content_type, 'json') || contains_ci(content_type, 'javascript')
		|| contains_ci(content_type, 'xml') || contains_ci(content_type, 'svg')
}

// has_prefix_ci compares a string prefix ignoring ASCII case without allocating.
fn has_prefix_ci(s string, lower_prefix string) bool {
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

// contains_ci searches for an ASCII-case-insensitive lowercase literal.
fn contains_ci(s string, lower_lit string) bool {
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
// that does.
fn add_vary(mut c vix.Ctx) ! {
	for value in c.resp.header_values(.vary) {
		for token in value.split(',') {
			t := token.trim_space()
			if t == '*' || strings.equal_fold(t, 'Accept-Encoding') {
				return
			}
		}
	}
	c.resp.append_header(.vary, 'Accept-Encoding')!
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
