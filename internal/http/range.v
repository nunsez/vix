module http

import strconv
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

// parse_range resolves one `Range: bytes=...` spec against a file size. A suffix
// range (`-N`) and an open-ended range (`N-`) are supported; a comma means
// multipart/byteranges, which needs a boundary generator, so it is ignored.
pub fn parse_range(header string, size i64) RangeSpec {
	unit := 'bytes='
	if header.len < unit.len || !strings.equal_fold(header[..unit.len], unit) {
		return RangeSpec{}
	}
	spec := header[unit.len..].trim_space()
	if spec.contains(',') {
		return RangeSpec{}
	}
	if size == 0 {
		return RangeSpec{
			kind: .unsatisfiable
		}
	}
	dash := spec.index('-') or { return RangeSpec{} }
	start_text := spec[..dash].trim_space()
	end_text := spec[dash + 1..].trim_space()
	if start_text == '' {
		suffix := strconv.parse_int(end_text, 10, 64) or { return RangeSpec{} }
		if suffix <= 0 {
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
	first := strconv.parse_int(start_text, 10, 64) or { return RangeSpec{} }
	if first < 0 || first >= size {
		return RangeSpec{
			kind: .unsatisfiable
		}
	}
	mut last := size - 1
	if end_text != '' {
		end := strconv.parse_int(end_text, 10, 64) or { return RangeSpec{} }
		if end < first {
			return RangeSpec{
				kind: .unsatisfiable
			}
		}
		if end < last {
			last = end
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
