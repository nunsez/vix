module http

import strings

// RangeKind is what a `Range` header asks for. `none` is also the answer to an
// absent, malformed or multi-range header, which a server may ignore and answer
// with the whole file.
pub enum RangeKind {
	none
	partial
	unsatisfiable
}

// RangeSpec is the resolved byte range: the first byte and how many bytes.
pub struct RangeSpec {
pub:
	kind   RangeKind
	start  i64
	length i64
}

// parse_range_digits parses one unsigned decimal position without accepting a
// sign or trailing bytes. A value above `i64` saturates to `max_i64`, because a
// syntactically valid but huge bound selects the end of the file or nothing,
// not a malformed header.
fn parse_range_digits(text string) ?i64 {
	if text == '' {
		return none
	}
	mut value := i64(0)
	for i in 0 .. text.len {
		c := text[i]
		if c < `0` || c > `9` {
			return none
		}
		digit := i64(c - `0`)
		if value > (max_i64 - digit) / 10 {
			value = max_i64
		} else {
			value = value * 10 + digit
		}
	}
	return value
}

// parse_range resolves one `Range: bytes=...` spec against a file size. A suffix
// range (`-N`) and an open-ended range (`N-`) are supported; a comma means
// multipart/byteranges, which needs a boundary generator, so it is ignored. A
// syntactically invalid spec is ignored; a valid spec that selects no bytes is
// unsatisfiable.
pub fn parse_range(header string, size i64) RangeSpec {
	unit := 'bytes='
	if header.len < unit.len || !strings.equal_fold(header[..unit.len], unit) {
		return RangeSpec{}
	}
	spec := header[unit.len..].trim_space()
	if spec.contains(',') {
		return RangeSpec{}
	}
	dash := spec.index('-') or { return RangeSpec{} }
	start_text := spec[..dash].trim_space()
	end_text := spec[dash + 1..].trim_space()
	if start_text == '' {
		suffix := parse_range_digits(end_text) or { return RangeSpec{} }
		if suffix == 0 || size == 0 {
			return RangeSpec{
				kind: .unsatisfiable
			}
		}
		if suffix >= size {
			return RangeSpec{
				kind:   .partial
				length: size
			}
		}
		return RangeSpec{
			kind:   .partial
			start:  size - suffix
			length: suffix
		}
	}
	first := parse_range_digits(start_text) or { return RangeSpec{} }
	mut last := size - 1
	if end_text != '' {
		end := parse_range_digits(end_text) or { return RangeSpec{} }
		if end < first {
			return RangeSpec{}
		}
		if end < last {
			last = end
		}
	}
	if first >= size {
		return RangeSpec{
			kind: .unsatisfiable
		}
	}
	return RangeSpec{
		kind:   .partial
		start:  first
		length: last - first + 1
	}
}

// if_range_holds reports whether a request's `If-Range` guard allows a range.
// An empty guard allows it; an entity tag is compared strongly with `etag`, and
// a date is compared with `last_modified`.
pub fn if_range_holds(guard string, etag string, last_modified string) bool {
	if guard == '' {
		return true
	}
	text := guard.trim_space()
	if text.starts_with('"') || text.starts_with('W/') {
		return etag != '' && !etag.starts_with('W/') && etag == text
	}
	return text == last_modified
}
