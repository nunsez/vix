module vix

import strings

// The response header block is a byte buffer of "Name: value\r\n" lines owned by
// the adapter and reused across requests. A handler writes it through `c.resp`, and
// the adapter serializes it after the chain returns, so a middleware may add a header
// before or after `next`. Writing bytes instead of a list of pairs is what keeps
// a response allocation-free: a header costs one append, not a slice growth.

// append_header adds a response header. Repeated names are kept in order, which
// is what `Set-Cookie` needs; use `set_header` to replace instead. A header the
// transport owns (`Content-Length`, `Transfer-Encoding`, `Connection`, `Date`)
// is ignored before its value is validated, since the adapter writes its own
// framing and clock.
//
// Prefer this over `append_header_custom`: the enum form checks the transport
// headers and `Content-Type` by comparing the value, while the string form folds
// the name case-insensitively four times.
pub fn (mut c Response) append_header(name HeaderName, value string) ! {
	c.write_named_header(name, value, false)!
}

// append_header_custom is `append_header` for a name `HeaderName` does not
// spell. A name or value with a line break is rejected, because it would let a
// value split the response; a transport header is ignored, as in `append_header`.
pub fn (mut c Response) append_header_custom(name string, value string) ! {
	c.append_header_raw(name, value, false)!
}

// commit makes every response header written so far survive an error render. A
// middleware that adds a header before `next` writes it into a response the
// renderer replaces when the handler fails, because a failed request answers from
// a clean response; a commit marks the header as part of the answer and not of
// the handler's attempt, so it reaches the client either way. The mark moves
// forward only, and `Response.reset` clears it.
//
// A header written after the commit is the handler's, and an error render drops
// it. Without any commit the renderer clears the whole block, which is the
// default for a handler that sets no header.
pub fn (mut c Response) commit() {
	c.committed = c.headers.len
}

// keep_header appends a response header and commits it, so it survives an error
// render. It is `append_header` followed by `commit`, for the case where the
// header is the reason to commit. The enum form is the cheaper one, as in
// `append_header`.
pub fn (mut c Response) keep_header(name HeaderName, value string) ! {
	c.write_named_header(name, value, false)!
	c.commit()
}

// keep_header_custom is `keep_header` for a name `HeaderName` does not spell.
pub fn (mut c Response) keep_header_custom(name string, value string) ! {
	c.append_header_raw(name, value, false)!
	c.commit()
}

// set_header replaces every value of `name` with `value`, or appends the header
// when it is absent. It scans the block once, so it costs more than
// `append_header` and is meant for the default-then-override case, not for the
// hot path. Like `append_header`, the enum form is the cheaper one.
pub fn (mut c Response) set_header(name HeaderName, value string) ! {
	c.write_named_header(name, value, true)!
}

// set_header_custom is `set_header` for a name `HeaderName` does not spell.
pub fn (mut c Response) set_header_custom(name string, value string) ! {
	c.append_header_raw(name, value, true)!
}

// delete_header removes every value of `name`. It scans the block once and does
// nothing when the header is absent.
pub fn (mut c Response) delete_header(name HeaderName) {
	c.delete_header_custom(name.str())
}

// delete_header_custom is `delete_header` for a name `HeaderName` does not spell.
pub fn (mut c Response) delete_header_custom(name string) {
	mut write := 0
	mut at := 0
	mut committed := 0
	for at < c.headers.len {
		end := header_line_end(c.headers, at)
		if !header_name_matches(c.headers, at, end, name) {
			line_len := end + 2 - at
			if write != at {
				unsafe {
					vmemmove(&u8(c.headers.data) + write, &u8(c.headers.data) + at, line_len)
				}
			}
			write += line_len
			committed = carry_mark(write, at, c.committed, committed)
		}
		at = end + 2
	}
	unsafe {
		c.headers.len = write
	}
	c.committed = committed
	if strings.equal_fold(name, HeaderName.content_type.str()) {
		c.content_type_set = false
	}
}

// content_type_or returns the content type the adapter writes for the body:
// an empty string when a handler set `Content-Type` itself, and `fallback`
// otherwise. The builder's default is a fallback, not a header, so an explicit
// header always wins without the adapter scanning the block.
pub fn (c &Response) content_type_or(fallback string) string {
	if c.content_type_set {
		return ''
	}
	return fallback
}

// header returns the first value of a response header the chain wrote, or
// `''`. It is the read side of `append_header`: a middleware can inspect what an inner
// layer set, and a test needs no parsed response.
pub fn (c &Response) header(name HeaderName) string {
	return header_value(c.headers, name.str())
}

// header_custom is `header` for a name `HeaderName` does not spell.
pub fn (c &Response) header_custom(name string) string {
	return header_value(c.headers, name)
}

// header_values returns every value of `name` in order, which is what a
// repeated header such as `Set-Cookie` needs.
pub fn (c &Response) header_values(name HeaderName) []string {
	return header_values(c.headers, name.str())
}

// header_value returns the first value of `name` in a raw response header block,
// the bytes `Response.headers` holds, or `''`. A test reads a finished response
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

// content_type_is_set reports whether a handler set `Content-Type` itself,
// which the adapter needs to choose between that header and the body's default.
pub fn (c &Response) content_type_is_set() bool {
	return c.content_type_set
}

// write_named_header validates and writes one header whose name the enum spells.
// The name is a compile-time constant, so only the value can carry a line break;
// the transport filter and the `Content-Type` flag are value comparisons here,
// where the string form needs a case-insensitive fold for each of them.
fn (mut c Response) write_named_header(name HeaderName, value string, replace bool) ! {
	if transport_header_name(name) {
		return
	}
	raw := name.str()
	if !valid_header_value(value) {
		return error('response header "${raw}" contains a line break')
	}
	if name == .content_type {
		c.content_type_set = true
	}
	c.write_header(raw, value, replace)
}

// append_header_raw validates and writes one header by a name the enum does not
// spell, replacing the existing values when `replace` is set. Every check is a
// case-insensitive string comparison, which is why the enum form is cheaper.
fn (mut c Response) append_header_raw(name string, value string, replace bool) ! {
	if name == '' {
		return error('response header name is empty')
	}
	if !valid_response_header(name, value) {
		return error('response header "${name}" contains a line break')
	}
	if transport_header(name) {
		return
	}
	content_type := HeaderName.content_type.str()
	if name.len == content_type.len && strings.equal_fold(name, content_type) {
		c.content_type_set = true
	}
	c.write_header(name, value, replace)
}

// write_header appends the header, or replaces every existing value when
// `replace` is set.
fn (mut c Response) write_header(name string, value string, replace bool) {
	if replace {
		c.replace_header(name, value)
		return
	}
	write_header_line(mut c.headers, name, value)
}

// replace_header rewrites the block in place with one value of `name`, keeping
// the order of the other lines and dropping the duplicates. The existing buffer
// is reused; it only grows when the new block does not fit.
fn (mut c Response) replace_header(name string, value string) {
	mut write := 0
	mut at := 0
	mut committed := 0
	mut found := false
	mut insert_at := 0
	mut replace_committed := false
	for at < c.headers.len {
		end := header_line_end(c.headers, at)
		if header_name_matches(c.headers, at, end, name) {
			if !found {
				found = true
				insert_at = write
				replace_committed = at < c.committed
			}
		} else {
			line_len := end + 2 - at
			if write != at {
				unsafe {
					vmemmove(&u8(c.headers.data) + write, &u8(c.headers.data) + at, line_len)
				}
			}
			write += line_len
			committed = carry_mark(write, at, c.committed, committed)
		}
		at = end + 2
	}
	if !found {
		write_header_line(mut c.headers, name, value)
		return
	}
	unsafe {
		c.headers.len = write
	}
	repl_len := name.len + 2 + value.len + 2
	needed := write + repl_len
	if c.headers.cap < needed {
		c.headers.grow_cap(needed)
	}
	tail := write - insert_at
	if tail > 0 {
		unsafe {
			vmemmove(&u8(c.headers.data) + insert_at + repl_len, &u8(c.headers.data) + insert_at,
				tail)
		}
	}
	unsafe {
		c.headers.len = insert_at
	}
	write_header_line(mut c.headers, name, value)
	unsafe {
		c.headers.len = needed
	}
	if replace_committed {
		committed += repl_len
	}
	c.committed = committed
}

// carry_mark returns the commit mark after `out_len` bytes of the rebuilt block,
// for a line that started at `at` of the old one: a line that was inside the old
// durable prefix stays inside it, and a line that was not leaves the mark where
// it is. Every rewrite calls it after each line it writes, so the mark cannot
// drift from the block.
@[inline]
fn carry_mark(out_len int, at int, old_mark int, mark int) int {
	if at < old_mark {
		return out_len
	}
	return mark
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
	return !name.contains('\r') && !name.contains('\n') && valid_header_value(value)
}

// valid_header_value rejects a value that contains a line break. A header name
// from `HeaderName` is a compile-time constant, so only the value needs the scan.
fn valid_header_value(value string) bool {
	return !value.contains('\r') && !value.contains('\n')
}

// transport_header reports whether the adapter owns the header, so a value a
// handler set cannot contradict what the transport writes: `Content-Length` is
// always the real length, `Transfer-Encoding` would ask for a framing the writer
// does not produce (and next to a `Content-Length` it is a smuggling pair), the
// connection lifetime is `ResponseControl.should_close`, not a header, and
// `Date` is the transport clock, which the adapter writes once per response.
fn transport_header_name(name HeaderName) bool {
	return match name {
		.content_length, .transfer_encoding, .connection, .date { true }
		else { false }
	}
}

// transport_header is `transport_header_name` for a name the enum does not
// spell; it folds the string case-insensitively because an application may write
// `content-length` in any case. A fold needs equal lengths, so the name's length
// picks the one header it could be: a name of another length is not a transport
// header without comparing a byte.
fn transport_header(key string) bool {
	return match key.len {
		4 { strings.equal_fold(key, HeaderName.date.str()) }
		10 { strings.equal_fold(key, HeaderName.connection.str()) }
		14 { strings.equal_fold(key, HeaderName.content_length.str()) }
		17 { strings.equal_fold(key, HeaderName.transfer_encoding.str()) }
		else { false }
	}
}
