module vix

import strings

// The response header block is a byte buffer of "Name: value\r\n" lines owned by
// the adapter and reused across requests. A handler writes it through `Ctx`, and
// the adapter serializes it after the chain returns, so a plug may add a header
// before or after `next`. Writing bytes instead of a list of pairs is what keeps
// a response allocation-free: a header costs one append, not a slice growth.

// append_header adds a response header. Repeated names are kept in order, which
// is what `Set-Cookie` needs; use `set_header` to replace instead. A header the
// transport owns (`Content-Length`, `Transfer-Encoding`, `Connection`) is
// ignored, since the adapter writes its own framing.
pub fn (mut c Ctx) append_header(name HeaderName, value string) ! {
	c.append_header_raw(name.str(), value, false)!
}

// append_header_custom is `append_header` for a name `HeaderName` does not
// spell. A name or value with a line break is rejected, because it would let a
// value split the response; a transport header is ignored, as in `append_header`.
pub fn (mut c Ctx) append_header_custom(name string, value string) ! {
	c.append_header_raw(name, value, false)!
}

// set_header replaces every value of `name` with `value`, or appends the header
// when it is absent. It scans the block once, so it costs more than
// `append_header` and is meant for the default-then-override case, not for the
// hot path.
pub fn (mut c Ctx) set_header(name HeaderName, value string) ! {
	c.append_header_raw(name.str(), value, true)!
}

// set_header_custom is `set_header` for a name `HeaderName` does not spell.
pub fn (mut c Ctx) set_header_custom(name string, value string) ! {
	c.append_header_raw(name, value, true)!
}

// delete_header removes every value of `name`. It scans the block once and does
// nothing when the header is absent.
pub fn (mut c Ctx) delete_header(name HeaderName) {
	c.delete_header_custom(name.str())
}

// delete_header_custom is `delete_header` for a name `HeaderName` does not spell.
pub fn (mut c Ctx) delete_header_custom(name string) {
	mut out := []u8{cap: c.resp_headers.len}
	mut at := 0
	for at < c.resp_headers.len {
		end := header_line_end(c.resp_headers, at)
		if !header_name_matches(c.resp_headers, at, end, name) {
			out << c.resp_headers[at..end + 2]
		}
		at = end + 2
	}
	c.resp_headers = out
	if strings.equal_fold(name, HeaderName.content_type.str()) {
		c.content_type_set = false
	}
}

// resp_content_type returns the content type the adapter writes for the body:
// an empty string when a handler set `Content-Type` itself, and `fallback`
// otherwise. The builder's default is a fallback, not a header, so an explicit
// header always wins without the adapter scanning the block.
pub fn (c &Ctx) resp_content_type(fallback string) string {
	if c.content_type_set {
		return ''
	}
	return fallback
}

// resp_header returns the first value of a response header the chain wrote, or
// `''`. It is the read side of `append_header`: a plug can inspect what an inner
// layer set, and a test needs no parsed response.
pub fn (c &Ctx) resp_header(name HeaderName) string {
	return header_value(c.resp_headers, name.str())
}

// resp_header_custom is `resp_header` for a name `HeaderName` does not spell.
pub fn (c &Ctx) resp_header_custom(name string) string {
	return header_value(c.resp_headers, name)
}

// resp_header_values returns every value of `name` in order, which is what a
// repeated header such as `Set-Cookie` needs.
pub fn (c &Ctx) resp_header_values(name HeaderName) []string {
	return header_values(c.resp_headers, name.str())
}

// header_value returns the first value of `name` in a raw response header block,
// the bytes `Ctx.resp_headers` holds, or `''`. A test reads a finished response
// through this or through `TestResponse.header`.
pub fn header_value(block []u8, name string) string {
	mut at := 0
	for at < block.len {
		end := header_line_end(block, at)
		if header_name_matches(block, at, end, name) {
			return block[at + name.len + 1..end].bytestr().trim_space()
		}
		at = end + 2
	}
	return ''
}

// header_values returns every value of `name` in a raw response header block, in
// order. A repeated header such as `Set-Cookie` is what needs it.
pub fn header_values(block []u8, name string) []string {
	mut out := []string{}
	mut at := 0
	for at < block.len {
		end := header_line_end(block, at)
		if header_name_matches(block, at, end, name) {
			out << block[at + name.len + 1..end].bytestr().trim_space()
		}
		at = end + 2
	}
	return out
}

// resp_content_type_is_set reports whether a handler set `Content-Type` itself,
// which the adapter needs to choose between that header and the body's default.
pub fn (c &Ctx) resp_content_type_is_set() bool {
	return c.content_type_set
}

// append_header_raw validates and writes one header by its raw name, replacing
// the existing values when `replace` is set. It is the one implementation behind
// the enum and the string forms of the public API.
fn (mut c Ctx) append_header_raw(name string, value string, replace bool) ! {
	if name == '' {
		return error('response header name is empty')
	}
	if !valid_response_header(name, value) {
		return error('response header "${name}" contains a line break')
	}
	if transport_header(name) {
		return
	}
	if strings.equal_fold(name, HeaderName.content_type.str()) {
		c.content_type_set = true
	}
	if replace {
		c.replace_header(name, value)
		return
	}
	write_header_line(mut c.resp_headers, name, value)
}

// replace_header rewrites the block with one value of `name`, keeping the order
// of the other lines and dropping the duplicates.
fn (mut c Ctx) replace_header(name string, value string) {
	mut out := []u8{cap: c.resp_headers.len + value.len + 4}
	mut at := 0
	mut replaced := false
	for at < c.resp_headers.len {
		end := header_line_end(c.resp_headers, at)
		if header_name_matches(c.resp_headers, at, end, name) {
			if !replaced {
				write_header_line(mut out, name, value)
				replaced = true
			}
		} else {
			out << c.resp_headers[at..end + 2]
		}
		at = end + 2
	}
	if !replaced {
		write_header_line(mut out, name, value)
	}
	c.resp_headers = out
}

// write_header_line appends one "Name: value\r\n" line to `out`.
fn write_header_line(mut out []u8, name string, value string) {
	unsafe {
		out.push_many(name.str, name.len)
		out.push_many(c': ', 2)
		out.push_many(value.str, value.len)
		out.push_many(c'\r\n', 2)
	}
}

// header_line_end returns the offset of the CR of the line that starts at `at`.
// The block is built by `write_header_line`, so a line always ends with CRLF; a
// hand-written block that does not is read to its end.
fn header_line_end(buf []u8, at int) int {
	mut e := at
	for e + 1 < buf.len {
		if buf[e] == `\r` && buf[e + 1] == `\n` {
			return e
		}
		e++
	}
	return buf.len
}

// header_name_matches reports whether the line `buf[at..end]` names `name`,
// compared case-insensitively. The colon is what separates the name from the
// value, so it is part of the check.
fn header_name_matches(buf []u8, at int, end int, name string) bool {
	if end - at < name.len + 1 || buf[at + name.len] != `:` {
		return false
	}
	for i in 0 .. name.len {
		c := buf[at + i]
		lowered := if c >= `A` && c <= `Z` { c + 32 } else { c }
		n := if name[i] >= `A` && name[i] <= `Z` { name[i] + 32 } else { name[i] }
		if lowered != n {
			return false
		}
	}
	return true
}

// valid_response_header rejects a name or a value that contains a line break. A
// `\r\n` in either one is response splitting, and this is the only place that
// sees a header before it reaches the socket.
fn valid_response_header(name string, value string) bool {
	return !name.contains('\r') && !name.contains('\n') && !value.contains('\r')
		&& !value.contains('\n')
}

// transport_header reports whether the adapter owns the header, so a value a
// handler set cannot contradict what the transport writes: `Content-Length` is
// always the real length, `Transfer-Encoding` would ask for a framing the writer
// does not produce (and next to a `Content-Length` it is a smuggling pair), and
// the connection lifetime is `ResponseControl.should_close`, not a header.
fn transport_header(key string) bool {
	return strings.equal_fold(key, HeaderName.content_length.str())
		|| strings.equal_fold(key, HeaderName.transfer_encoding.str())
		|| strings.equal_fold(key, HeaderName.connection.str())
}
