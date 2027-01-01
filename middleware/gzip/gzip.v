module gzip

import vix
import vix.internal.bytes as vbytes
import vix.internal.heap as vheap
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
	// 9 (most effort), with the same meaning as zlib's. Four is the default.
	level int = 4
	// scratch_buffer_max limits the capacity of the per-lane output buffer kept
	// for a Bytes body between requests. Zero keeps it unbounded.
	scratch_buffer_max int
}

// CompressorScratch is one request slot's reusable compressor and the output
// buffer a Bytes body needs. The DEFLATE tables survive from one request to the
// next; gzip_into resets the encoder state itself, so reset only has to satisfy
// the scratch contract.
struct CompressorScratch {
mut:
	compressor         &Deflater = unsafe { nil }
	scratch_buffer_max int
	// out is the reusable output buffer for a Bytes body, whose uncompressed
	// bytes already occupy body_buf and cannot be overwritten in place. It is
	// swapped with body_buf after compression.
	out []u8
}

fn (mut s CompressorScratch) reset() {
	if s.scratch_buffer_max > 0 && s.out.cap > s.scratch_buffer_max {
		vheap.release(s.out)
		s.out = []u8{}
	} else {
		s.out.clear()
	}
}

// new returns a middleware that compresses a text response with gzip when the
// client accepts gzip, and leaves the response alone otherwise.
//
// The middleware runs after the handler: it looks at the finished response,
// adds `Vary: Accept-Encoding` to an eligible body, and when `Accept-Encoding`
// allows gzip replaces the body with its compressed form and sets
// `Content-Encoding: gzip` if that makes the body smaller; an incompressible body
// goes out as it is with `Vary` still set. It compresses every eligible response
// on every request and keeps no copy, so a cached body is never served in place of
// the current one.
//
// The framework passes the application to the middleware factory at
// registration, and the factory registers the per-request compressor scratch
// there: the DEFLATE tables are reused across requests, one slot per concurrent
// request. `level` selects the DEFLATE compression level from 0 to 9 and defaults
// to 4. `scratch_buffer_max` caps the per-lane Bytes output buffer kept between
// requests; zero leaves it unbounded.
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
	limit := opts.scratch_buffer_max
	if limit < 0 {
		panic('vix.middleware.gzip: GzipOpts.scratch_buffer_max must not be negative, got ${limit}')
	}
	return fn [level, limit] (app &vix.App) vix.Layer {
		if isnil(app) {
			panic('vix.middleware.gzip: install the middleware on an App, not a standalone Router')
		}
		key := app.scratch[CompressorScratch](
			factory: fn [level, limit] () vix.Resettable {
				return &CompressorScratch{
					scratch_buffer_max: limit
					compressor:         Deflater.new(level)
				}
			}
		)
		return fn [key] (next vix.Handler) vix.Handler {
			return fn [key, next] (mut c vix.Ctx) ! {
				next(mut c)!
				compress_response(mut c, key)!
			}
		}
	}
}

// compress_response applies the middleware's rules to the finished response.
fn compress_response(mut c vix.Ctx, key vix.ScratchKey) ! {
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
		vix.BytesView { c.resp.body.bytes().len }
		else { return }
	}
	if body_len < min_size || !response_content_type_is_compressible(c) {
		return
	}
	add_vary(mut c)!
	if !accepts_gzip(c.req.raw_header(vix.HeaderName.accept_encoding.str())) {
		return
	}
	mut scratch := c.scratch[CompressorScratch](key)
	match c.resp.body {
		vix.Text {
			// The text lives in its own string, so the compressed stream goes
			// straight into the response buffer without an intermediate copy.
			raw := unsafe { c.resp.body.value.str.vbytes(c.resp.body.value.len) }
			scratch.compressor.gzip_into(raw, mut c.resp.body_buf)
			if c.resp.body_buf.len >= raw.len {
				// Gzip did not shrink the body: send the original and keep Vary,
				// since the answer still depends on Accept-Encoding.
				c.resp.body_buf.clear()
				return
			}
		}
		vix.Bytes {
			// The uncompressed bytes occupy body_buf, so compress into another
			// buffer and swap it with the scratch buffer, keeping both allocations
			// for the next request.
			scratch.compressor.gzip_into(c.resp.body_buf, mut scratch.out)
			if scratch.out.len >= c.resp.body_buf.len {
				scratch.out.clear()
				return
			}
			old := c.resp.body_buf
			c.resp.body_buf = scratch.out
			scratch.out = old
		}
		vix.BytesView {
			// The borrowed view is only valid for the request, so compress into the
			// scratch buffer and hand its owned copy to the response.
			raw := c.resp.body.bytes()
			scratch.compressor.gzip_into(raw, mut scratch.out)
			if scratch.out.len >= raw.len {
				scratch.out.clear()
				return
			}
			old := c.resp.body_buf
			c.resp.body_buf = scratch.out
			scratch.out = old
		}
		else { return }
	}
	c.resp.body = vix.Bytes{}
	c.resp.set_header(.content_encoding, 'gzip')!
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
