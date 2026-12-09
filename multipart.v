module vix

import os
import strings

// Multipart is the parsed body of a `multipart/form-data` request, with the
// parts in wire order. A handler reads it through `Request.multipart`:
//
//	form := c.req.multipart()!
//	for part in form.parts {
//		if part.file_name != '' {
//			part.save(upload_dir)!
//		}
//	}
//
// The part data is a view into the body, not a copy: a buffered body is the
// adapter's slice and a streamed one is the buffer `body_str` filled. It is valid
// only for the request, like every other borrowed value.
pub struct Multipart {
pub:
	parts []Part
mut:
	// owned is the body a streamed request was read into. The parts point inside
	// it, so it is kept alive as long as the parsed form is.
	owned string
}

// Part is one `multipart/form-data` part: the form field name, the client's file
// name when the part is an upload, the media type the client declared, and the
// bytes. `file_name` is `''` for a plain field.
pub struct Part {
pub:
	name         string
	file_name    string
	content_type string
	data         []u8
}

// multipart returns the parsed `multipart/form-data` body. The body is read once,
// like every body accessor, and the declared `Content-Type` must carry a
// `boundary`; anything else is a `400 invalid_multipart`.
//
// A buffered body is parsed in place, so a part is a view into the adapter's
// slice and nothing is copied. A streamed body is read under the application's
// `max_body_size`, through the same `body_str` a handler would call, so the
// dispatcher's limit is the only limit and an over-limit body is its `413`.
//
// The parser is all or nothing: a malformed body is a `400`, never a truncated
// list of parts.
pub fn (mut c Request) multipart() !Multipart {
	c.check_alive('multipart')
	if isnil(c.raw) {
		return multipart_error('the request has no body')
	}
	if c.raw.body_taken {
		return body_consumed_error()
	}
	boundary := multipart_boundary(c.raw_header(HeaderName.content_type.str()))!
	match c.raw.source {
		Buffered {
			if err := c.body_limit_error(i64(c.raw.source.data.len)) {
				return err
			}
			c.raw.body_taken = true
			return Multipart{
				parts: parse_multipart(c.raw.source.data, boundary)!
			}
		}
		Streaming {
			// body_str reads the stream once, under the limit, into the buffer the
			// returned string points at. The form owns that string, so the part
			// views stay valid as long as it does.
			body := c.body_str()!
			data := unsafe { body.str.vbytes(body.len) }
			return Multipart{
				parts: parse_multipart(data, boundary)!
				owned: body
			}
		}
	}
}

// field returns the value of the first plain part named `name`, as a string. A
// part with a file name is not a field, so `field('avatar')` is `none` for an
// upload; use `file` for that. An absent field and an empty one are different
// answers, which is why the result is an Option: an empty value is `some('')`.
//
// The value is copied into the string; a handler that wants the bytes without
// the copy reads `Part.data` from `parts`.
pub fn (m &Multipart) field(name string) ?string {
	for i in 0 .. m.parts.len {
		part := m.parts[i]
		if part.file_name == '' && part.name == name {
			return part.data.bytestr()
		}
	}
	return none
}

// file returns the first part named `name` that carries a file name, which is
// the upload half of a form. A plain field is not a file, so `file('title')` is
// `none`; `field` is the accessor for that. The part is returned by value: its
// `data` is still the view into the body, and the caller does not hold a pointer
// into the form.
pub fn (m &Multipart) file(name string) ?Part {
	for i in 0 .. m.parts.len {
		part := m.parts[i]
		if part.file_name != '' && part.name == name {
			return part
		}
	}
	return none
}

// save writes the part to `dir` under its file name and returns the path. It is
// the upload half of a form: a part with no file name is an error, and a name
// that could leave `dir` — a path separator, a drive or a `.`/`..` segment — is
// refused instead of being rewritten, so a client cannot choose the directory.
pub fn (p &Part) save(dir string) !string {
	if p.file_name == '' {
		return fail(
			status:  400
			code:    'invalid_multipart'
			message: 'the part "${p.name}" has no file name'
		)
	}
	name := part_file_name(p.file_name)!
	path := os.join_path_single(dir, name)
	os.write_bytes(path, p.data)!
	return path
}

// part_file_name validates the file name of an upload. It accepts one path
// component only: a separator, a NUL byte, a colon or a dot segment is refused,
// because those are the spellings that turn a name into a path outside `dir`.
fn part_file_name(name string) !string {
	if name == '' || name == '.' || name == '..' {
		return fail(
			status:  400
			code:    'invalid_multipart'
			message: 'the part file name "${name}" is not a file name'
		)
	}
	for b in name.bytes() {
		if b == 0 || b == `/` || b == `\\` || b == `:` {
			return fail(
				status:  400
				code:    'invalid_multipart'
				message: 'the part file name "${name}" escapes the target directory'
			)
		}
	}
	return name
}

// multipart_error is the `400` a malformed form is answered with. The body is
// never partially accepted, so every parse failure is this one error.
fn multipart_error(message string) IError {
	return fail(status: 400, code: 'invalid_multipart', message: message)
}

// multipart_boundary extracts the boundary from a `Content-Type` value. The
// media type must be `multipart/form-data` and the boundary must be present,
// non-empty, at most 70 bytes and free of control bytes, so a header cannot
// steer the parser with a delimiter it cannot express on the wire. The scan
// reads byte ranges and copies only the boundary, because a form request has no
// other reason to allocate before the body is parsed.
fn multipart_boundary(content_type []u8) !string {
	if content_type.len == 0 {
		return multipart_error('the request has no Content-Type')
	}
	mut i := 0
	for i < content_type.len && is_ows(content_type[i]) {
		i++
	}
	media_start := i
	for i < content_type.len && content_type[i] != `;` {
		i++
	}
	mut media_end := i
	for media_end > media_start && is_ows(content_type[media_end - 1]) {
		media_end--
	}
	if !fold_eq(unsafe { content_type[media_start..media_end] }, 'multipart/form-data') {
		return multipart_error('the request is not multipart/form-data')
	}
	for i < content_type.len {
		i++ // the ';' that ends the previous entry
		for i < content_type.len && is_ows(content_type[i]) {
			i++
		}
		name_start := i
		for i < content_type.len && content_type[i] != `=` && content_type[i] != `;` {
			i++
		}
		mut name_end := i
		for name_end > name_start && is_ows(content_type[name_end - 1]) {
			name_end--
		}
		if i >= content_type.len || content_type[i] != `=` {
			continue
		}
		i++
		for i < content_type.len && is_ows(content_type[i]) {
			i++
		}
		mut value_start := i
		mut value_end := i
		if i < content_type.len && content_type[i] == `"` {
			i++
			value_start = i
			for i < content_type.len && content_type[i] != `"` {
				i++
			}
			if i >= content_type.len {
				return multipart_error('the multipart boundary has an unterminated quote')
			}
			value_end = i
			i++
		} else {
			for i < content_type.len && content_type[i] != `;` {
				i++
			}
			value_end = i
			for value_end > value_start && is_ows(content_type[value_end - 1]) {
				value_end--
			}
		}
		if !fold_eq(unsafe { content_type[name_start..name_end] }, 'boundary') {
			continue
		}
		boundary := unsafe { content_type[value_start..value_end] }.bytestr()
		if boundary.len == 0 || boundary.len > 70 {
			return multipart_error('the multipart boundary has an invalid length')
		}
		for b in boundary.bytes() {
			if b < 0x20 || b == 0x7f {
				return multipart_error('the multipart boundary has a control byte')
			}
		}
		return boundary
	}
	return multipart_error('the Content-Type has no boundary')
}

// is_ows reports whether `b` is optional whitespace in a header value.
fn is_ows(b u8) bool {
	return b == ` ` || b == `\t`
}

// parse_multipart walks the body once and returns its parts in wire order. It
// never accepts a prefix: a missing header terminator, a missing closing
// delimiter or a malformed delimiter line is the same `400`.
fn parse_multipart(data []u8, boundary string) ![]Part {
	mut parts := []Part{}
	mut delimiter := []u8{cap: boundary.len + 2}
	delimiter << `-`
	delimiter << `-`
	delimiter << unsafe { boundary.str.vbytes(boundary.len) }
	mut pos := multipart_find(data, 0, delimiter) or {
		return multipart_error('the multipart body has no boundary')
	}
	for {
		mut cursor := pos + delimiter.len
		if cursor + 1 < data.len && data[cursor] == `-` && data[cursor + 1] == `-` {
			return parts
		}
		// A delimiter line may carry transport padding before its CRLF.
		for cursor < data.len && (data[cursor] == ` ` || data[cursor] == `\t`) {
			cursor++
		}
		if cursor + 1 >= data.len || data[cursor] != `\r` || data[cursor + 1] != `\n` {
			return multipart_error('a multipart boundary line is malformed')
		}
		cursor += 2
		header_end := multipart_find_headers_end(data, cursor) or {
			return multipart_error('a multipart part has no header terminator')
		}
		part := multipart_part_headers(unsafe { data[cursor..header_end] })!
		body_start := header_end + 4
		next := multipart_find(data, body_start, delimiter) or {
			return multipart_error('a multipart part has no closing boundary')
		}
		// `next` is the first byte of the delimiter; the two bytes before it are
		// the CRLF that belongs to the delimiter line, not to the part.
		// The slice is a view: a part body is the largest thing in the request and
		// a copy of it would defeat parsing a buffered body in place.
		parts << Part{
			name:         part.name
			file_name:    part.file_name
			content_type: part.content_type
			data:         unsafe { data[body_start..next - 2] }
		}
		pos = next
	}
}

// multipart_find returns the index of the first delimiter that starts the body
// or follows a CRLF, so the same search finds the first boundary after an
// optional preamble and every later one after a part. The search runs through
// the stdlib's byte scanner, which skips to the first byte of the delimiter with
// `memchr` instead of comparing every position.
fn multipart_find(data []u8, from int, delimiter []u8) ?int {
	if data.len == 0 || delimiter.len == 0 {
		return none
	}
	body := unsafe { tos(data.data, data.len) }
	needle := unsafe { tos(delimiter.data, delimiter.len) }
	mut at := from
	for at + delimiter.len <= data.len {
		i := body.index_after_(needle, at)
		if i < 0 {
			return none
		}
		if i == 0 || (i >= 2 && data[i - 1] == `\n` && data[i - 2] == `\r`) {
			return i
		}
		at = i + 1
	}
	return none
}

// multipart_find_headers_end returns the index of the CRLFCRLF that ends a part's
// header block, or none when the part has no headers at all.
@[direct_array_access]
fn multipart_find_headers_end(data []u8, from int) ?int {
	mut i := from
	for i + 3 < data.len {
		if data[i] == `\r` && data[i + 1] == `\n` && data[i + 2] == `\r` && data[i + 3] == `\n` {
			return i
		}
		i++
	}
	return none
}

// multipart_part_headers reads the two headers a form part needs: the
// `Content-Disposition` that carries the field name and the file name, and the
// `Content-Type` the client declared. Every other header is ignored.
fn multipart_part_headers(raw []u8) !Part {
	mut name := ''
	mut file_name := ''
	mut content_type := ''
	mut i := 0
	for i < raw.len {
		line := next_header_line(raw, i) or { break }
		key := unsafe { raw[line.key_start..line.key_end] }
		if fold_eq(key, 'content-disposition') {
			disposition := multipart_disposition(unsafe { raw[line.value_start..line.value_end] })!
			name = disposition.name
			file_name = disposition.file_name
		} else if fold_eq(key, 'content-type') {
			mut value_start := line.value_start
			mut value_end := line.value_end
			for value_start < value_end && is_ows(raw[value_start]) {
				value_start++
			}
			for value_end > value_start && is_ows(raw[value_end - 1]) {
				value_end--
			}
			content_type = unsafe { raw[value_start..value_end] }.bytestr()
		}
		i = line.next
	}
	if name == '' {
		return multipart_error('a multipart part has no field name')
	}
	return Part{
		name:         name
		file_name:    file_name
		content_type: content_type
	}
}

// Disposition is the parsed `Content-Disposition` of a part.
struct Disposition {
mut:
	name      string
	file_name string
}

// multipart_disposition parses `form-data; name="a"; filename="b"`. The scanner
// follows quotes, so a `;` or an escaped quote inside a value does not split it.
// It reads the value as byte ranges and copies only the name and the file name,
// which are the two strings the part exposes.
fn multipart_disposition(value []u8) !Disposition {
	mut i := 0
	for i < value.len && value[i] != `;` {
		i++
	}
	mut media_start := 0
	for media_start < i && is_ows(value[media_start]) {
		media_start++
	}
	mut media_end := i
	for media_end > media_start && is_ows(value[media_end - 1]) {
		media_end--
	}
	if !fold_eq(unsafe { value[media_start..media_end] }, 'form-data') {
		return multipart_error('a multipart part is not form-data')
	}
	mut disposition := Disposition{}
	for i < value.len {
		i++ // the ';' that ends the previous entry
		for i < value.len && is_ows(value[i]) {
			i++
		}
		name_start := i
		for i < value.len && value[i] != `=` && value[i] != `;` {
			i++
		}
		mut name_end := i
		for name_end > name_start && is_ows(value[name_end - 1]) {
			name_end--
		}
		if i >= value.len || value[i] != `=` {
			continue
		}
		i++
		for i < value.len && is_ows(value[i]) {
			i++
		}
		mut param := ''
		if i < value.len && value[i] == `"` {
			i++
			param_start := i
			mut escaped := false
			for i < value.len && value[i] != `"` {
				if value[i] == `\\` && i + 1 < value.len {
					escaped = true
					i += 2
					continue
				}
				i++
			}
			if i >= value.len {
				return multipart_error('a Content-Disposition value has an unterminated quote')
			}
			param_end := i
			i++ // the closing quote
			param = if escaped {
				multipart_unescape(unsafe { value[param_start..param_end] })
			} else {
				unsafe { value[param_start..param_end] }.bytestr()
			}
		} else {
			param_start := i
			for i < value.len && value[i] != `;` {
				i++
			}
			mut param_end := i
			for param_end > param_start && is_ows(value[param_end - 1]) {
				param_end--
			}
			param = unsafe { value[param_start..param_end] }.bytestr()
		}
		if fold_eq(unsafe { value[name_start..name_end] }, 'name') {
			disposition.name = param
		} else if fold_eq(unsafe { value[name_start..name_end] }, 'filename') {
			disposition.file_name = param
		}
	}
	return disposition
}

// multipart_unescape removes the quoted-pair backslashes of a disposition value.
// It is the only path that builds a string byte by byte, because an escaped
// value is the rare case.
fn multipart_unescape(value []u8) string {
	mut sb := strings.new_builder(value.len)
	mut i := 0
	for i < value.len {
		if value[i] == `\\` && i + 1 < value.len {
			i++
		}
		sb.write_u8(value[i])
		i++
	}
	return sb.str()
}
