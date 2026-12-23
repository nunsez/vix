module gzip

import compress.deflate
import hash.crc32
import vix
import vix.internal.bytes as vbytes
import vix.internal.http as ihttp

// min_size is the smallest body the middleware compresses. Gzip framing and the
// header cost more than a small body saves, so a short answer is left as it is.
const min_size = 256

// GzipOpts configures the gzip middleware. Every field has a default, so
// `new()` is the common call and a caller names only the fields it changes.
@[params]
pub struct GzipOpts {
pub:
	// level is the DEFLATE compression level from 0 (stored, no compression) to
	// 9 (most effort), with the same meaning as zlib's. Six is the default.
	level int = 6
}

// CompressorScratch is one request slot's reusable compressor. The DEFLATE
// tables survive from one request to the next; compress_raw resets the stream
// state itself, so reset only has to satisfy the scratch contract.
struct CompressorScratch {
mut:
	compressor &deflate.Compressor = unsafe { nil }
}

fn (mut s CompressorScratch) reset() {
}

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
// The framework passes the application to the middleware factory at
// registration, and the factory registers the per-request compressor scratch
// there: the DEFLATE tables are reused across requests, one slot per concurrent
// request. `level` selects the DEFLATE compression level from 0 to 9 and defaults
// to 6.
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
pub fn new(opts GzipOpts) vix.Middleware {
	level := opts.level
	if level < 0 || level > 9 {
		panic('vix.middleware.gzip: GzipOpts.level must be in 0..9, got ${level}')
	}
	xfl := match level {
		9 { u8(2) }
		1 { u8(4) }
		else { u8(0) }
	}
	return fn [level, xfl] (app &vix.App) vix.Layer {
		if isnil(app) {
			panic('vix.middleware.gzip: install the middleware on an App, not a standalone Router')
		}
		key := app.scratch[CompressorScratch](
			factory: fn [level] () vix.Resettable {
				return &CompressorScratch{
					compressor: deflate.new_compressor(level) or {
						panic('vix.middleware.gzip: cannot create a compressor: ${err.msg()}')
					}
				}
			}
		)
		return fn [key, xfl] (next vix.Handler) vix.Handler {
			return fn [key, xfl, next] (mut c vix.Ctx) ! {
				next(mut c)!
				compress_response(mut c, key, xfl)!
			}
		}
	}
}

// compress_response applies the middleware's rules to the finished response.
fn compress_response(mut c vix.Ctx, key vix.ScratchKey, xfl u8) ! {
	status := c.resp.status
	if status < 200 || status == 204 || status == 205 || status == 304 {
		return
	}
	if value := ihttp.header_value(c.resp.headers, vix.HeaderName.content_encoding.str()) {
		if value.len > 0 {
			return
		}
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
	mut scratch := c.scratch[CompressorScratch](key)
	payload := scratch.compressor.compress_raw(raw) or { return }
	// The trailer covers the uncompressed bytes, and for a Bytes body `raw` is
	// a view into body_buf, which is cleared below to hold the compressed answer.
	crc := crc32.sum(raw)
	plain_len := u32(raw.len)
	c.resp.body_buf.clear()
	append_gzip_header(mut c.resp.body_buf, xfl)
	c.resp.body_buf << payload
	append_u32_le(mut c.resp.body_buf, crc)
	append_u32_le(mut c.resp.body_buf, plain_len)
	c.resp.body = vix.Bytes{}
	c.resp.set_header(.content_encoding, 'gzip')!
}

// append_gzip_header writes the 10-byte RFC 1952 header with no optional
// fields. XFL is 2 for level 9 and 4 for level 1, as zlib writes it.
fn append_gzip_header(mut out []u8, xfl u8) {
	out << u8(0x1f)
	out << u8(0x8b)
	out << u8(0x08)
	out << u8(0x00)
	out << u8(0x00)
	out << u8(0x00)
	out << u8(0x00)
	out << u8(0x00)
	out << xfl
	out << u8(0xff)
}

// append_u32_le appends v in little-endian order.
fn append_u32_le(mut out []u8, v u32) {
	out << u8(v & 0xff)
	out << u8((v >> 8) & 0xff)
	out << u8((v >> 16) & 0xff)
	out << u8((v >> 24) & 0xff)
}

// response_content_type_is_compressible reports whether the content type the
// adapter will write is worth compressing. An explicit header wins over the
// builder's default, and both are inspected in place without copying.
fn response_content_type_is_compressible(c &vix.Ctx) bool {
	if value := ihttp.header_value(c.resp.headers, vix.HeaderName.content_type.str()) {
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
	return vbytes.has_prefix_fold(content_type, 'text/')
		|| vbytes.contains_fold(content_type, 'json')
		|| vbytes.contains_fold(content_type, 'javascript')
		|| vbytes.contains_fold(content_type, 'xml') || vbytes.contains_fold(content_type, 'svg')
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
		end := ihttp.header_line_end(headers, at)
		if ihttp.header_name_matches(headers, at, end, name) {
			value := headers[at + name.len + 1..end]
			mut i := 0
			for {
				mut stop := i
				for stop < value.len && value[stop] != `,` {
					stop++
				}
				token := vbytes.trim_space(value[i..stop])
				if token.len == 1 && token[0] == `*` {
					return true
				}
				if vbytes.equal_fold(token, 'accept-encoding') {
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
		if (end - start == 4 && vbytes.equal_fold(header[start..end], 'gzip'))
			|| (end - start == 6 && vbytes.equal_fold(header[start..end], 'x-gzip')) {
			return !q_zero
		}
		if end - start == 1 && header[start] == `*` {
			star = !q_zero
		}
	}
	return star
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
