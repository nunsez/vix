module vix

import strconv
import vix.url

// FormField is one plain field of a parsed form: the name the client sent and its
// decoded value. Fields keep wire order, so a form that repeats a name is read in
// the order it was written.
pub struct FormField {
pub:
	name  string
	value string
}

// Form is the parsed body of a form request, whichever encoding it used. A handler
// reads it through `Request.form`:
//
//	form := c.req.form()!
//	name := form.value('name') or { '' }
//	if avatar := form.file('avatar') {
//		avatar.save(upload_dir)!
//	}
//
// A `multipart/form-data` body keeps its file parts in `files`; an
// `application/x-www-form-urlencoded` body has only `fields`. The form is parsed
// once per request and cached, so a middleware and the handler that follows it see
// the same values.
pub struct Form {
pub:
	fields []FormField
	files  []Part
}

// value returns the value of the first field named `name`. An absent field and a
// field whose value is empty are different answers: the first is `none`, the
// second is `some('')`.
pub fn (f &Form) value(name string) ?string {
	for field in f.fields {
		if field.name == name {
			return field.value
		}
	}
	return none
}

// has reports whether the form carries a field named `name`, whether its value is
// empty or not.
pub fn (f &Form) has(name string) bool {
	return f.value(name) != none
}

// file returns the first file part named `name`, or `none` when the form has no
// such upload. A plain field is not a file, so `file('name')` is `none` for it;
// `value` is the accessor for that.
pub fn (f &Form) file(name string) ?Part {
	for part in f.files {
		if part.name == name {
			return part
		}
	}
	return none
}

// FormValue is the result of a single-field form lookup: `value` is none when the
// field is absent and some('') when the field is present but empty.
pub struct FormValue {
pub:
	value ?string
}

// form_value returns the value of one form field. It is the fast path for a handler
// that needs one or two fields: a urlencoded body is scanned in place and only the
// matched value is decoded, while a multipart body goes through form(). An absent
// field and an empty one are different answers: none and some('').
//
// A buffered body is scanned in place and is not consumed, so a later form() or
// body_str() still works; a streamed body is read once and cached. A body of
// another type is a `400 invalid_form`.
pub fn (mut c Request) form_value(name string) !FormValue {
	c.check_alive('form_value')
	if !isnil(c.form_ptr) {
		return FormValue{
			value: c.form_ptr.value(name)
		}
	}
	if isnil(c.raw) {
		return FormValue{}
	}
	kind := c.header(.content_type)
	if form_media_is(kind, 'application/x-www-form-urlencoded') {
		if c.body_ready {
			return FormValue{
				value: find_form_value(c.cached_body, name)
			}
		}
		if c.raw.body_taken {
			return body_consumed_error()
		}
		match c.raw.source {
			Buffered {
				if err := c.body_limit_error(i64(c.raw.source.data.len)) {
					return err
				}
				if c.raw.source.data.len == 0 {
					return FormValue{}
				}
				// The scan reads the adapter's bytes in place; the view does not
				// outlive the call and nothing retains it. The body stays unread,
				// so a later form() or body_str() still works.
				view := unsafe { tos(c.raw.source.data.data, c.raw.source.data.len) }
				return FormValue{
					value: find_form_value(view, name)
				}
			}
			Streaming {
				body := c.body_str()!
				return FormValue{
					value: find_form_value(body, name)
				}
			}
		}
	}
	if form_media_is(kind, 'multipart/form-data') {
		form := c.form()!
		return FormValue{
			value: form.value(name)
		}
	}
	if c.raw.body_length() != 0 {
		return fail(
			status:  400
			code:    'invalid_form'
			message: 'the request body is not a form: expected application/x-www-form-urlencoded or multipart/form-data'
		)
	}
	return FormValue{}
}

// form_int parses one field strictly. A missing, empty or malformed value is a
// `400 invalid_form`; it is never a silent zero.
pub fn (mut c Request) form_int(name string) !int {
	value := c.form_value(name)!.value or { return missing_param_error('form', name) }
	if value == '' {
		return missing_param_error('form', name)
	}
	return int(strconv.parse_int(value, 10, 32) or {
		return invalid_param('form', name, 'an integer')
	})
}

// find_form_value scans a urlencoded body for the first pair named `name` and
// decodes only the matched value. The name is compared with its escapes decoded on
// the fly, so the scan allocates nothing until it finds the field.
fn find_form_value(body string, name string) ?string {
	mut start := 0
	for i := 0; i <= body.len; i++ {
		if i < body.len && body[i] != `&` {
			continue
		}
		if i > start {
			pair := body[start..i]
			eq := pair.index_u8(`=`)
			name_end := if eq < 0 { pair.len } else { eq }
			if form_name_matches(pair, 0, name_end, name) {
				if eq < 0 {
					return ''
				}
				value := pair[eq + 1..]
				return percent_decode(value.str, value.len, true)
			}
		}
		start = i + 1
	}
	return none
}

// form_name_matches compares one still-encoded urlencoded key with a plain name,
// decoding `%XX` and `+` on the fly. A malformed escape is compared literally, the
// same rule percent_decode applies to a value.
@[direct_array_access]
fn form_name_matches(raw string, start int, end int, name string) bool {
	mut j := 0
	mut i := start
	for i < end {
		mut b := raw[i]
		if b == `%` && i + 2 < end {
			high := url.hex_val(raw[i + 1])
			low := url.hex_val(raw[i + 2])
			if high != 255 && low != 255 {
				b = high << 4 | low
				i += 3
			} else {
				i++
			}
		} else {
			if b == `+` {
				b = ` `
			}
			i++
		}
		if j >= name.len || b != name[j] {
			return false
		}
		j++
	}
	return j == name.len
}

// form parses the request body as a form and caches the result for the rest of the
// request. It accepts `application/x-www-form-urlencoded` and
// `multipart/form-data`; a body of another type is a `400 invalid_form`, and a
// request with no body is an empty form.
//
// The body is read once, like every other body accessor: call `form` instead of
// `body_str` or `multipart` when a handler needs both a field and an upload. A
// second `form` call returns the cached value and does not read the body again.
pub fn (mut c Request) form() !Form {
	c.check_alive('form')
	if !isnil(c.form_ptr) {
		return *c.form_ptr
	}
	mut form := &Form{}
	if !isnil(c.raw) {
		kind := c.header(.content_type)
		if form_media_is(kind, 'multipart/form-data') {
			form = form_from_multipart(c.multipart()!)
		} else if form_media_is(kind, 'application/x-www-form-urlencoded') {
			form = form_from_urlencoded(c.body_str()!)
		} else if c.raw.body_length() != 0 {
			return fail(
				status:  400
				code:    'invalid_form'
				message: 'the request body is not a form: expected application/x-www-form-urlencoded or multipart/form-data'
			)
		}
	}
	c.form_ptr = form
	return *form
}

// form_media_is compares the media type of a `Content-Type` value without
// allocating: the comparison stops at `;` and ignores ASCII case, the same way
// `multipart_boundary` reads the header.
fn form_media_is(content_type string, media string) bool {
	mut end := content_type.len
	semi := content_type.index_u8(`;`)
	if semi >= 0 {
		end = semi
	}
	for end > 0 && is_ows(content_type[end - 1]) {
		end--
	}
	if end != media.len {
		return false
	}
	return fold_eq(unsafe { content_type.str.vbytes(end) }, media)
}

// form_from_urlencoded parses an `application/x-www-form-urlencoded` body. A `+`
// is a space, a percent escape is decoded, and a pair without `=` has an empty
// value.
fn form_from_urlencoded(body string) &Form {
	mut fields := []FormField{}
	mut start := 0
	for i := 0; i <= body.len; i++ {
		if i == body.len || body[i] == `&` {
			if i > start {
				pair := body[start..i]
				eq := pair.index_u8(`=`)
				name := if eq < 0 {
					percent_decode(pair.str, pair.len, true)
				} else {
					percent_decode(pair.str, eq, true)
				}
				value := if eq >= 0 {
					percent_decode(pair[eq + 1..].str, pair.len - eq - 1, true)
				} else {
					''
				}
				fields << FormField{
					name:  name
					value: value
				}
			}
			start = i + 1
		}
	}
	return &Form{
		fields: fields
	}
}

// form_from_multipart turns a parsed multipart body into a form. A part with a
// file name is an upload and goes to `files`; every other part is a field.
fn form_from_multipart(body Multipart) &Form {
	mut fields := []FormField{}
	mut files := []Part{}
	for part in body.parts {
		if part.file_name == '' {
			fields << FormField{
				name:  part.name
				value: part.data.bytestr()
			}
		} else {
			files << part
		}
	}
	return &Form{
		fields: fields
		files:  files
	}
}
