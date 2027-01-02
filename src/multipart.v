module vix

import io
import os
import strings
import time
import vix.internal.bytes as vbytes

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
// A buffered body is parsed in place, so a part is a view into the adapter's
// slice. A streamed body is read as it arrives, so a part lives in the parser's
// buffer, and a file part over `MultipartOpts.memory_threshold` is written to a
// temp file instead. Either way the data is valid only for the request.
pub struct Multipart {
pub:
	parts []Part
}

// Part is one `multipart/form-data` part: the form field name, the client's file
// name when the part is an upload, the media type the client declared, and the
// bytes. `file_name` is `''` for a plain field.
//
// `data` holds the bytes when the part stayed in memory, which is always the case
// for a buffered body and for a streamed part under the threshold. A streamed
// file part over the threshold is on disk instead: `path` holds the temp file and
// `data` is empty. `bytes` and `save` work for either, so a handler that does not
// care where the bytes are does not read `data` or `path`.
pub struct Part {
pub:
	name         string
	file_name    string
	content_type string
	data         []u8
	// path is the temp file of a part that spilled. The framework removes it
	// after the request, so a handler that wants to keep the file must move it
	// out before returning.
	path string
	// size is the length of the part in bytes, whatever the storage.
	size int
}

// MultipartOpts configures where a streamed form keeps its bytes. A file part is
// held in memory up to `memory_threshold` bytes and written to a temp file under
// `temp_dir` past it; a plain field never spills. A buffered body is already in
// memory, so its parts are views and neither setting applies.
//
//	app.configure(multipart: MultipartOpts{memory_threshold: 4 << 20})
@[params]
pub struct MultipartOpts {
pub:
	memory_threshold i64
	temp_dir         string
}

// default_multipart_threshold is how much of a streamed file part stays in memory
// before it moves to a temp file.
const default_multipart_threshold = i64(1 << 20)

// resolved fills the unset fields of a `MultipartOpts` with their defaults.
pub fn (o MultipartOpts) resolved() MultipartOpts {
	threshold := if o.memory_threshold <= 0 {
		default_multipart_threshold
	} else {
		o.memory_threshold
	}
	dir := if o.temp_dir == '' { os.temp_dir() } else { o.temp_dir }
	return MultipartOpts{
		memory_threshold: threshold
		temp_dir:         dir
	}
}

// multipart returns the parsed `multipart/form-data` body. The body is read once,
// like every body accessor, and the declared `Content-Type` must carry a
// `boundary`; anything else is a `400 invalid_multipart`.
//
// A buffered body is parsed in place, so a part is a view into the adapter's
// slice and nothing is copied. A streamed body is read through `body_reader`, so
// the application's `max_body_size` is enforced while the parser reads and an
// over-limit body is its `413`; a file part over the threshold spills to a temp
// file that the request removes afterwards.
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
				parts: parse_multipart_buffered(c.raw.source.data, boundary, c.raw)!
			}
		}
		Streaming {
			mut reader := c.body_reader()!
			return Multipart{
				parts: parse_multipart_streamed(mut reader, boundary, c.raw.source.length,
					c.multipart_opts(), c.raw)!
			}
		}
	}
}

// multipart_opts is the application's multipart settings, or the defaults when
// the request has no application behind it, as in a unit test that builds a
// `Ctx` by hand.
fn (c &Request) multipart_opts() MultipartOpts {
	if isnil(c.app_ptr) {
		return MultipartOpts{}.resolved()
	}
	return c.app_ptr.multipart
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
//
// A part that stayed in memory is written from `data`; a part that spilled is
// copied from its temp file, so the copy is streamed and the file is never held
// whole. The temp file is still removed with the request.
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
	if p.path != '' {
		os.cp(p.path, path, os.CopyParams{})!
	} else {
		os.write_bytes(path, p.data)!
	}
	return path
}

// bytes returns the part's bytes, wherever they are. A part that stayed in memory
// returns `data` without a copy; a spilled one is read from its temp file, so a
// handler that reads a large upload whole pays for holding it in memory.
pub fn (p &Part) bytes() ![]u8 {
	if p.path != '' {
		return os.read_bytes(p.path)
	}
	return p.data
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

// MultipartParam is one `; name=value` entry scanned from a media type or a
// `Content-Disposition` value. The ranges index the scanned bytes, so the caller
// copies only the values it keeps.
struct MultipartParam {
	found       bool
	name_start  int
	name_end    int
	value_start int
	value_end   int
	quoted      bool
	escaped     bool
}

// MultipartScanner walks the `; name=value` entries of a media type or a
// `Content-Disposition` value without allocating.
struct MultipartScanner {
	value []u8
mut:
	pos int
}

// next scans one parameter. It skips separators and optional whitespace, follows
// quoted values (including escaped quotes) and advances `pos` past the parameter.
// The caller keeps its own allocation-free loop over the returned ranges.
fn (mut s MultipartScanner) next() !MultipartParam {
	mut i := s.pos
	for i < s.value.len {
		for i < s.value.len && (vbytes.is_ows(s.value[i]) || s.value[i] == `;`) {
			i++
		}
		if i >= s.value.len {
			break
		}
		name_start := i
		for i < s.value.len && s.value[i] != `=` && s.value[i] != `;` {
			i++
		}
		mut name_end := i
		for name_end > name_start && vbytes.is_ows(s.value[name_end - 1]) {
			name_end--
		}
		if i >= s.value.len || s.value[i] != `=` {
			continue
		}
		i++
		for i < s.value.len && vbytes.is_ows(s.value[i]) {
			i++
		}
		mut value_start := i
		mut value_end := i
		mut quoted := false
		mut escaped := false
		if i < s.value.len && s.value[i] == `"` {
			quoted = true
			i++
			value_start = i
			for i < s.value.len && s.value[i] != `"` {
				if s.value[i] == `\\` && i + 1 < s.value.len {
					escaped = true
					i += 2
					continue
				}
				i++
			}
			if i >= s.value.len {
				return multipart_error('a multipart parameter has an unterminated quote')
			}
			value_end = i
			i++
		} else {
			for i < s.value.len && s.value[i] != `;` {
				i++
			}
			value_end = i
			for value_end > value_start && vbytes.is_ows(s.value[value_end - 1]) {
				value_end--
			}
		}
		s.pos = i
		return MultipartParam{
			found:       true
			name_start:  name_start
			name_end:    name_end
			value_start: value_start
			value_end:   value_end
			quoted:      quoted
			escaped:     escaped
		}
	}
	s.pos = s.value.len
	return MultipartParam{}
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
	for i < content_type.len && vbytes.is_ows(content_type[i]) {
		i++
	}
	media_start := i
	for i < content_type.len && content_type[i] != `;` {
		i++
	}
	mut media_end := i
	for media_end > media_start && vbytes.is_ows(content_type[media_end - 1]) {
		media_end--
	}
	if !fold_eq(unsafe { content_type[media_start..media_end] }, 'multipart/form-data') {
		return multipart_error('the request is not multipart/form-data')
	}
	mut scanner := MultipartScanner{
		value: content_type
		pos:   i
	}
	for scanner.pos < content_type.len {
		param := scanner.next()!
		if !param.found {
			break
		}
		if !fold_eq(unsafe { content_type[param.name_start..param.name_end] }, 'boundary') {
			continue
		}
		boundary := unsafe { content_type[param.value_start..param.value_end] }.bytestr()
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

// MultipartParser walks a `multipart/form-data` body once and returns its parts
// in wire order. The whole body may already be in `buf` (a buffered request), in
// which case every part is a view into it; otherwise bytes arrive through
// `reader` and a part is collected, a file part spilling to a temp file past the
// threshold. It never accepts a prefix: a missing header terminator, a missing
// closing delimiter or a malformed delimiter line is the same `400`.
struct MultipartParser {
mut:
	reader    BodyReader // read only when `buffered` is false
	buf       []u8
	buffered  bool
	eof       bool
	delimiter []u8
	expected  i64 // the declared body length, or -1 when the transport does not know
	opts      MultipartOpts
	parts     []Part
	raw       &RawRequest // where the temp files are registered for cleanup
}

// parse_multipart_buffered parses a body the adapter already holds. The parts are
// views into `data`, so nothing is copied and no temp file is created.
fn parse_multipart_buffered(data []u8, boundary string, raw &RawRequest) ![]Part {
	mut p := MultipartParser{
		reader:    BodyReader{
			stream: io.Reader(unsafe { nil })
			raw:    raw
		}
		buf:       data
		buffered:  true
		eof:       true
		delimiter: multipart_delimiter(boundary)
		raw:       raw
	}
	return p.parse()
}

// parse_multipart_streamed parses a body as it arrives. The reader enforces the
// application's body limit, so the parser never reads past it.
fn parse_multipart_streamed(mut reader BodyReader, boundary string, expected i64, opts MultipartOpts, raw &RawRequest) ![]Part {
	mut p := MultipartParser{
		reader:    reader
		// The declared length is the only hint the parser has, so it reserves the
		// same buffer `body_str` would: one allocation for a body that announces
		// its size.
		buf:       []u8{cap: body_reserve_for(expected)}
		expected:  expected
		delimiter: multipart_delimiter(boundary)
		opts:      opts.resolved()
		raw:       raw
	}
	return p.parse()
}

// multipart_delimiter builds the `--boundary` bytes every part is separated by.
fn multipart_delimiter(boundary string) []u8 {
	mut delimiter := []u8{cap: boundary.len + 2}
	delimiter << `-`
	delimiter << `-`
	delimiter << unsafe { boundary.str.vbytes(boundary.len) }
	return delimiter
}

fn (mut p MultipartParser) parse() ![]Part {
	mut pos := p.find_delimiter()!
	for {
		mut cursor := pos + p.delimiter.len
		p.ensure(cursor + 2)!
		if p.buf[cursor] == `-` && p.buf[cursor + 1] == `-` {
			// The closing delimiter ends the form; the epilogue is read so the
			// connection has nothing left of the body.
			p.drain()!
			return p.parts
		}
		// A delimiter line may carry transport padding before its CRLF.
		for cursor < p.buf.len && (p.buf[cursor] == ` ` || p.buf[cursor] == `\t`) {
			cursor++
		}
		p.ensure(cursor + 2)!
		if p.buf[cursor] != `\r` || p.buf[cursor + 1] != `\n` {
			return multipart_error('a multipart boundary line is malformed')
		}
		cursor += 2
		header_end := p.find_headers_end(cursor)!
		part := multipart_part_headers(unsafe { p.buf[cursor..header_end] })!
		body_start := header_end + 4
		next, finished := p.parse_part(part, body_start)!
		p.parts << finished
		spilled := finished.path != ''
		copy_data := !p.buffered && !spilled && next - 2 - body_start <= p.buf.len - next
		if p.buffered {
			// The body is parsed in place and never read again, so the view of the
			// same slice stays valid.
			p.buf = unsafe { p.buf[next..] }
		} else if copy_data || spilled {
			p.keep_tail(next)
		} else {
			tail := p.buf[next..].clone()
			// Reserve what the rest of the declared body could need, so the next
			// part appends into the allocation instead of growing by doubling.
			mut next_buf := []u8{cap: body_reserve_for(p.expected - p.raw.body_read)}
			next_buf << tail
			p.buf = next_buf
		}
		pos = 0
	}
	return p.parts
}

// parse_part reads one part's body up to its delimiter and returns the delimiter
// offset and the finished part. The defer closes a spilled temp file on every
// error path, so a malformed body or a failed write cannot leak the descriptor;
// `finish` closes it on success and the close is idempotent.
fn (mut p MultipartParser) parse_part(part Part, body_start int) !(int, Part) {
	mut from := body_start
	// The delimiter search resumes where a split delimiter could still start,
	// so a long part is scanned once instead of once per read.
	mut scan := from
	mut body := PartBody{
		is_file:  part.file_name != ''
		temp_dir: p.opts.temp_dir
		raw:      p.raw
	}
	defer {
		if body.spilled {
			body.file.close()
		}
	}
	mut next := -1
	for {
		if i := multipart_find(p.buf, scan, p.delimiter) {
			// The two bytes before the delimiter are the CRLF of its line, not
			// part of the body.
			if i < from + 2 {
				return multipart_error('a multipart part has no closing boundary')
			}
			next = i
			break
		}
		if p.eof {
			return multipart_error('a multipart part has no closing boundary')
		}
		scan = if p.buf.len > p.delimiter.len + 2 {
			p.buf.len - p.delimiter.len - 2
		} else {
			0
		}
		// A file part over the threshold moves its body to a temp file and
		// keeps only the bytes that could still start a delimiter, so a large
		// upload never grows `buf`.
		keep := p.delimiter.len + 2
		if body.is_file && p.buf.len > from + int(p.opts.memory_threshold) {
			end := p.buf.len - keep
			if end > from {
				body.spill(p.buf, from, end)!
				p.keep_tail(end)
				from = 0
				scan = 0
			}
		}
		p.fill()!
	}
	// A streamed part is a view into `buf`, so the next part needs the buffer.
	// One of the two has to move: copy the part when it is the smaller one and
	// keep the allocation, otherwise copy the tail into a new buffer.
	copy_data := !p.buffered && !body.spilled && next - 2 - from <= p.buf.len - next
	finished := body.finish(part, p.buf, from, next - 2, copy_data)!
	return next, finished
}

// keep_tail drops the consumed prefix of `buf` and keeps the rest at the front,
// so the allocation survives and `fill` appends into it instead of reallocating.
fn (mut p MultipartParser) keep_tail(from int) {
	if from == 0 {
		return
	}
	tail := p.buf.len - from
	unsafe {
		vmemcpy(p.buf.data, &u8(p.buf.data) + from, tail)
		p.buf.len = tail
	}
}

// find_delimiter returns the index of the first delimiter, after an optional
// preamble, reading more of the body when the buffer does not hold it yet.
fn (mut p MultipartParser) find_delimiter() !int {
	for {
		if i := multipart_find(p.buf, 0, p.delimiter) {
			return i
		}
		if !(p.fill()!) {
			return multipart_error('the multipart body has no boundary')
		}
	}
}

// find_headers_end returns the index of the CRLFCRLF that ends a part's header
// block, reading more of the body when the buffer does not hold it yet.
fn (mut p MultipartParser) find_headers_end(from int) !int {
	for {
		if i := multipart_find_headers_end(p.buf, from) {
			return i
		}
		if !(p.fill()!) {
			return multipart_error('a multipart part has no header terminator')
		}
	}
}

// ensure reads more of the body until `buf` holds at least `n` bytes. A body that
// ends first is malformed.
fn (mut p MultipartParser) ensure(n int) ! {
	for p.buf.len < n {
		if !(p.fill()!) {
			return multipart_error('a multipart body ended unexpectedly')
		}
	}
}

// fill reads one chunk of the body into `buf`. It returns false at the end of
// the body, which the caller distinguishes from a read failure.
fn (mut p MultipartParser) fill() !bool {
	if p.eof {
		return false
	}
	start := p.buf.len
	unsafe {
		p.buf.grow_len(body_chunk)
	}
	n := p.reader.read(mut p.buf[start..]) or {
		unsafe {
			p.buf.len = start
		}
		if err is io.Eof {
			p.eof = true
			return false
		}
		return err
	}
	// Setting the length keeps the capacity, so the next read appends instead of
	// reallocating; `trim` may copy a shared buffer.
	unsafe {
		p.buf.len = start + n
	}
	if n == 0 {
		p.eof = true
		return false
	}
	return true
}

// drain reads the rest of a streamed body, so the transport has nothing left of
// it and the connection can be reused.
fn (mut p MultipartParser) drain() ! {
	if p.eof {
		return
	}
	mut chunk := []u8{len: body_chunk}
	for {
		n := p.reader.read(mut chunk) or {
			if err is io.Eof {
				p.eof = true
				return
			}
			return err
		}
		if n == 0 {
			p.eof = true
			return
		}
	}
}

// PartBody is the storage of one part that is read as it arrives. Its bytes stay
// in `buf` until the part ends — a part under the threshold is then a view, not a
// copy — and a file part over the threshold moves to a temp file so the body is
// never held whole in memory.
struct PartBody {
mut:
	file     os.File
	path     string
	size     int
	spilled  bool
	is_file  bool
	temp_dir string
	raw      &RawRequest // where the temp file is registered as soon as it exists
}

// spill writes `buf[from..to]` to the part's temp file, creating it on the first
// call. The bytes are the part's body: the caller keeps back everything that
// could still start a delimiter.
fn (mut b PartBody) spill(buf []u8, from int, to int) ! {
	if !b.spilled {
		temp := multipart_temp_file(b.temp_dir)!
		b.file = temp.file
		b.path = temp.path
		b.spilled = true
		// Register the file before writing, so a malformed body that ends the parse
		// with this part half-read still has its file removed with the request.
		b.raw.temp_paths << b.path
	}
	if to > from {
		b.file.write(unsafe { buf[from..to] }) or {
			b.file.close()
			return err
		}
		b.size += to - from
	}
}

// finish closes a spilled file and returns the part. A part that stayed in memory
// is a view into `buf` unless `copy_data` is set, which is how the caller keeps it
// after reusing the buffer.
fn (mut b PartBody) finish(part Part, buf []u8, from int, to int, copy_data bool) !Part {
	if b.spilled {
		if to > from {
			b.file.write(unsafe { buf[from..to] }) or {
				b.file.close()
				return err
			}
			b.size += to - from
		}
		b.file.close()
		return Part{
			name:         part.name
			file_name:    part.file_name
			content_type: part.content_type
			path:         b.path
			size:         b.size
		}
	}
	data := if copy_data { unsafe { buf[from..to] }.clone() } else { unsafe { buf[from..to] } }
	return Part{
		name:         part.name
		file_name:    part.file_name
		content_type: part.content_type
		data:         data
		size:         to - from
	}
}

// MultipartTemp is an open temp file and the path it was created at.
struct MultipartTemp {
	file os.File
	path string
}

// multipart_temp_file creates an exclusive temp file in `dir`. The name carries
// the pid and a monotonic tick, and the create is exclusive, so two requests that
// pick the same name cannot share a file: the loser retries.
fn multipart_temp_file(dir string) !MultipartTemp {
	for attempt in 0 .. 100 {
		name := 'vix-upload-${os.getpid()}-${time.sys_mono_now()}-${attempt}'
		path := os.join_path(dir, name)
		file := os.open_file(path, 'wx', 0o600) or { continue }
		return MultipartTemp{
			file: file
			path: path
		}
	}
	return error('cannot create a temp file in "${dir}"')
}

// cleanup_temp removes the temp files a spilled form created. The dispatcher runs
// it after the handler, so a file the handler did not move out is deleted with the
// request.
fn (mut c Request) cleanup_temp() {
	raw := c.raw
	if isnil(raw) || raw.temp_paths.len == 0 {
		return
	}
	for path in raw.temp_paths {
		os.rm(path) or {}
	}
	raw.temp_paths.clear()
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
			for value_start < value_end && vbytes.is_ows(raw[value_start]) {
				value_start++
			}
			for value_end > value_start && vbytes.is_ows(raw[value_end - 1]) {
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
	for media_start < i && vbytes.is_ows(value[media_start]) {
		media_start++
	}
	mut media_end := i
	for media_end > media_start && vbytes.is_ows(value[media_end - 1]) {
		media_end--
	}
	if !fold_eq(unsafe { value[media_start..media_end] }, 'form-data') {
		return multipart_error('a multipart part is not form-data')
	}
	mut disposition := Disposition{}
	mut scanner := MultipartScanner{
		value: value
		pos:   i
	}
	for scanner.pos < value.len {
		param := scanner.next()!
		if !param.found {
			break
		}
		name := unsafe { value[param.name_start..param.name_end] }
		is_name := fold_eq(name, 'name')
		is_file := !is_name && fold_eq(name, 'filename')
		if !is_name && !is_file {
			continue
		}
		mut text := ''
		if param.quoted && param.escaped {
			text = multipart_unescape(unsafe { value[param.value_start..param.value_end] })
		} else {
			text = unsafe { value[param.value_start..param.value_end] }.bytestr()
		}
		if is_name {
			disposition.name = text
		} else {
			disposition.file_name = text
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
