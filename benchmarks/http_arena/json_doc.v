module main

// The `json` profile's document: the body is parsed into a flat tape, every array
// in it is reversed and rotated right by `k`, and the tape is written back.
//
// The parser is written here instead of using `json2` because of one requirement
// the arena's checker enforces value by value: a number comes back with the type
// it arrived with, and `1.0` is not `1`. A decoder that maps a number to `f64`
// writes `1.0` back as `1`, so the tape keeps the span of every number in the
// source and writes it out unchanged.
//
// Strings, on the other hand, must come back decoded: an escape is a spelling,
// not a value, so `"x\u0041"` is answered as `"xA"` and re-escaped only where
// JSON requires it. A string without an escape is a view of the source and is
// never materialised; one with escapes is decoded once, while it is parsed.
//
// The tape is three flat arrays: a node per value, the child indices of every
// container, and the decoded bytes of the strings that needed them. Reordering an
// array swaps indices and never values, so a document is transformed without
// copying anything, and writing it is one walk of the tape.
//
//	doc := parse_json('{"a":[1,2.0]}')!
//	doc.reorder(1)
//	out := doc.encode() // {"a":[2.0,1]}
import math.bits
import vix

// max_depth bounds the nesting the parser accepts. A document deeper than this
// is refused with a 400 rather than allowed to grow the stack.
const max_depth = 128

enum JKind as u8 {
	null
	boolean
	number
	string
	array
	object
}

// JNode is one JSON value. `off` and `n` are the span of a number or a string in
// the source, or the run of its children in `kids`; for a decoded string they are
// its span in `strs`.
struct JNode {
mut:
	kind JKind
	// flag is a boolean's value. For a string it says the bytes are in `strs`
	// rather than in the source.
	flag bool
	off  u32
	n    u32
}

// JDoc is a parsed document: the source it came from and the tape that describes
// it. `src` must outlive the document, because numbers and unescaped strings are
// written from it.
//
// reorder changes the tape in place, so a document is reordered once and encoded
// after it; parsing again is what gives another one.
struct JDoc {
mut:
	src []u8
	// root is the index of the document's value. A container's node is added after
	// its children, so the root is the last node of the tape and not node zero.
	root  u32
	nodes []JNode
	kids  []u32
	strs  []u8
}

// JParser is one parse: the bytes, how far into them it has read, and the tape it
// is filling.
struct JParser {
	src []u8
mut:
	pos   int
	bad   bool
	nodes []JNode
	kids  []u32
	// tmp holds the children of the containers being parsed: a container's run in
	// `kids` is only contiguous once it closes.
	tmp  []u32
	strs []u8
}

// parse_json reads one JSON document and refuses anything after it.
fn parse_json(src []u8) !JDoc {
	mut p := JParser{
		src:   src
		// One node per eight bytes of source and one child index per thirty-two
		// are close for the corpus: they save the growth of the tape without
		// trusting the input for more.
		nodes: []JNode{cap: src.len / 8 + 16}
		kids:  []u32{cap: src.len / 32 + 8}
		tmp:   []u32{cap: 16}
	}
	p.skip_space()
	root := p.value(0)!
	p.skip_space()
	if p.pos != src.len {
		return error('trailing bytes at ${p.pos}')
	}
	return JDoc{
		src:   src
		root:  root
		nodes: p.nodes
		kids:  p.kids
		strs:  p.strs
	}
}

@[direct_array_access; inline]
fn (mut p JParser) skip_space() {
	for p.pos < p.src.len {
		c := p.src[p.pos]
		if c != ` ` && c != `\n` && c != `\r` && c != `\t` {
			return
		}
		p.pos++
	}
}

// add appends one node while there is room: `<<` is a call per value, and this is
// the hottest append in the parser.
@[inline]
fn (mut p JParser) add(node JNode) u32 {
	if p.nodes.len < p.nodes.cap {
		unsafe {
			(&JNode(p.nodes.data))[p.nodes.len] = node
			p.nodes.len++
		}
	} else {
		p.nodes << node
	}
	return u32(p.nodes.len - 1)
}

@[inline]
fn (mut p JParser) kid(x u32) {
	if p.tmp.len < p.tmp.cap {
		unsafe {
			(&u32(p.tmp.data))[p.tmp.len] = x
			p.tmp.len++
		}
	} else {
		p.tmp << x
	}
}

// value parses one value and returns its index on the tape.
@[direct_array_access]
fn (mut p JParser) value(depth int) !u32 {
	if p.pos >= p.src.len {
		return error('a value was expected at ${p.pos}')
	}
	return match p.src[p.pos] {
		`{` { p.object(depth)! }
		`[` { p.array(depth)! }
		`"` { p.string_node()! }
		`t` { p.literal('true', true)! }
		`f` { p.literal('false', false)! }
		`n` { p.literal_null()! }
		else {
			if p.src[p.pos] != `-` && !is_digit(p.src[p.pos]) {
				return error('a value was expected at ${p.pos}')
			}
			p.number()!
		}
	}
}

fn (mut p JParser) literal(word string, flag bool) !u32 {
	if p.pos + word.len > p.src.len
		|| unsafe { C.memcmp(&u8(p.src.data) + p.pos, word.str, word.len) } != 0 {
		return error('a value was expected at ${p.pos}')
	}
	p.pos += word.len
	return p.add(JNode{
		kind: .boolean
		flag: flag
	})
}

fn (mut p JParser) literal_null() !u32 {
	if p.pos + 4 > p.src.len
		|| unsafe { C.memcmp(&u8(p.src.data) + p.pos, c'null', 4) } != 0 {
		return error('a value was expected at ${p.pos}')
	}
	p.pos += 4
	return p.add(JNode{
		kind: .null
	})
}

@[direct_array_access]
fn (mut p JParser) object(depth int) !u32 {
	if depth > max_depth {
		return error('nesting deeper than ${max_depth}')
	}
	p.pos++ // `{`
	mark := p.tmp.len
	p.skip_space()
	if p.pos < p.src.len && p.src[p.pos] == `}` {
		p.pos++
		return p.close(.object, mark, 0)
	}
	mut members := 0
	for {
		p.skip_space()
		if p.pos >= p.src.len || p.src[p.pos] != `"` {
			return error('a key was expected at ${p.pos}')
		}
		p.kid(p.string_node()!)
		p.skip_space()
		if p.pos >= p.src.len || p.src[p.pos] != `:` {
			return error('`:` was expected at ${p.pos}')
		}
		p.pos++
		p.skip_space()
		p.kid(p.value(depth + 1)!)
		members++
		p.skip_space()
		if p.pos >= p.src.len {
			return error('the object is not closed')
		}
		c := p.src[p.pos]
		p.pos++
		if c == `}` {
			break
		}
		if c != `,` {
			return error('`,` or `}` was expected at ${p.pos - 1}')
		}
	}
	return p.close(.object, mark, u32(members))
}

@[direct_array_access]
fn (mut p JParser) array(depth int) !u32 {
	if depth > max_depth {
		return error('nesting deeper than ${max_depth}')
	}
	p.pos++ // `[`
	mark := p.tmp.len
	p.skip_space()
	if p.pos < p.src.len && p.src[p.pos] == `]` {
		p.pos++
		return p.close(.array, mark, 0)
	}
	for {
		p.skip_space()
		p.kid(p.value(depth + 1)!)
		p.skip_space()
		if p.pos >= p.src.len {
			return error('the array is not closed')
		}
		c := p.src[p.pos]
		p.pos++
		if c == `]` {
			break
		}
		if c != `,` {
			return error('`,` or `]` was expected at ${p.pos - 1}')
		}
	}
	return p.close(.array, mark, u32(p.tmp.len - mark))
}

// close moves the children gathered since mark into `kids` and adds the container
// that owns them.
fn (mut p JParser) close(kind JKind, mark int, n u32) u32 {
	off := u32(p.kids.len)
	count := p.tmp.len - mark
	if count > 0 {
		unsafe {
			p.kids.push_many(&u32(p.tmp.data) + mark, count)
			p.tmp.len = mark
		}
	}
	return p.add(JNode{
		kind: kind
		off:  off
		n:    n
	})
}

// string_node parses a string value. One without escapes is a view of the source;
// one with them is decoded into `strs` and the tape points there.
fn (mut p JParser) string_node() !u32 {
	p.pos++ // the opening quote
	start := p.pos
	mut i := start
	for i < p.src.len {
		for i + 8 <= p.src.len {
			m := special8(unsafe { &u8(p.src.data) + i })
			if m != 0 {
				i += bits.trailing_zeros_64(m) >> 3 // the first special byte
				break
			}
			i += 8
		}
		if i >= p.src.len {
			break
		}
		c := p.src[i]
		if c == `"` {
			p.pos = i + 1
			return p.add(JNode{
				kind: .string
				off:  u32(start)
				n:    u32(i - start)
			})
		}
		if c == `\\` {
			break
		}
		if c < 0x20 {
			return error('a control character in a string at ${i}')
		}
		i++
	}
	if i >= p.src.len {
		return error('the string is not closed')
	}
	return p.string_escaped(start, i)
}

// string_escaped decodes a string from its first backslash and writes the result
// into `strs`. Decoded text is never longer than its source, so the room reserved
// for the rest of the source is room for the whole string.
@[direct_array_access]
fn (mut p JParser) string_escaped(start int, from int) !u32 {
	off := p.strs.len
	need := off + p.src.len - start
	if p.strs.cap < need {
		unsafe { p.strs.grow_cap(need - p.strs.cap) }
	}
	mut i := from
	mut o := off
	mut run := start // the bytes from run to i go out in one copy
	for i < p.src.len {
		for i + 8 <= p.src.len {
			m := special8(unsafe { &u8(p.src.data) + i })
			if m != 0 {
				i += bits.trailing_zeros_64(m) >> 3
				break
			}
			i += 8
		}
		if i >= p.src.len {
			break
		}
		c := p.src[i]
		if c != `"` && c != `\\` && c >= 0x20 {
			i++
			continue
		}
		unsafe {
			vmemcpy(&u8(p.strs.data) + o, &u8(p.src.data) + run, i - run)
		}
		o += i - run
		if c == `"` {
			p.pos = i + 1
			unsafe {
				p.strs.len = o
			}
			return p.add(JNode{
				kind: .string
				flag: true
				off:  u32(off)
				n:    u32(o - off)
			})
		}
		if c < 0x20 {
			return error('a control character in a string at ${i}')
		}
		if i + 1 >= p.src.len {
			break
		}
		e := p.src[i + 1]
		i += 2
		run = i
		mut b := u8(0)
		match e {
			`"`, `\\`, `/` {
				b = e
			}
			`b` {
				b = 0x08
			}
			`f` {
				b = 0x0c
			}
			`n` {
				b = `\n`
			}
			`r` {
				b = `\r`
			}
			`t` {
				b = `\t`
			}
			`u` {
				mut cp := p.hex4(i)!
				i += 4
				if cp >= 0xdc00 && cp <= 0xdfff {
					return error('a lone surrogate at ${i}')
				}
				if cp >= 0xd800 && cp <= 0xdbff {
					// A high surrogate is only valid as the first half of a pair.
					if i + 1 >= p.src.len || p.src[i] != `\\` || p.src[i + 1] != `u` {
						return error('a lone surrogate at ${i}')
					}
					lo := p.hex4(i + 2)!
					if lo < 0xdc00 || lo > 0xdfff {
						return error('a lone surrogate at ${i}`')
					}
					i += 6
					cp = 0x10000 + (cp - 0xd800) * 1024 + (lo - 0xdc00)
				}
				o += utf8_to(unsafe { &u8(p.strs.data) }, o, cp)
				run = i
				continue
			}
			else { return error('an unknown escape at ${i}') }
		}
		unsafe {
			(&u8(p.strs.data))[o] = b
		}
		o++
	}
	return error('the string is not closed')
}

// special8 flags, in the high bit of each byte, which of the eight bytes at `p` is
// a quote, a backslash or below 0x20: the has-less and has-zero word tests. A byte
// above a flagged one may be flagged wrongly and the lowest one never is, so the
// lowest set bit is the first special byte of the word.
@[inline]
fn special8(p &u8) u64 {
	mut w := u64(0)
	unsafe { C.memcpy(&w, p, 8) }
	q := w ^ 0x2222222222222222
	b := w ^ 0x5c5c5c5c5c5c5c5c
	return ((w - 0x2020202020202020) & ~w | (q - 0x0101010101010101) & ~q | (b - 0x0101010101010101) & ~b) & 0x8080808080808080
}

// hex4 reads four hex digits at `at`.
@[direct_array_access]
fn (p &JParser) hex4(at int) !u32 {
	if at + 4 > p.src.len {
		return error('a short \\u escape at ${at}')
	}
	mut cp := u32(0)
	for k in at .. at + 4 {
		c := p.src[k]
		cp <<= 4
		if c >= `0` && c <= `9` {
			cp |= u32(c - `0`)
		} else if c >= `a` && c <= `f` {
			cp |= u32(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			cp |= u32(c - `A`) + 10
		} else {
			return error('a bad hex digit at ${k}')
		}
	}
	return cp
}

// utf8_to writes code point `cp` as UTF-8 at `p + o` and returns how many bytes it
// took.
fn utf8_to(p &u8, o int, cp u32) int {
	unsafe {
		if cp < 0x80 {
			p[o] = u8(cp)
			return 1
		}
		if cp < 0x800 {
			p[o] = u8(0xc0 | (cp >> 6))
			p[o + 1] = u8(0x80 | (cp & 0x3f))
			return 2
		}
		if cp < 0x10000 {
			p[o] = u8(0xe0 | (cp >> 12))
			p[o + 1] = u8(0x80 | ((cp >> 6) & 0x3f))
			p[o + 2] = u8(0x80 | (cp & 0x3f))
			return 3
		}
		p[o] = u8(0xf0 | (cp >> 18))
		p[o + 1] = u8(0x80 | ((cp >> 12) & 0x3f))
		p[o + 2] = u8(0x80 | ((cp >> 6) & 0x3f))
		p[o + 3] = u8(0x80 | (cp & 0x3f))
		return 4
	}
}

@[inline]
fn is_digit(c u8) bool {
	return c >= `0` && c <= `9`
}

// number checks the grammar of a number and keeps its span. Nothing is converted:
// the literal goes back exactly as it arrived, which is what the checker compares.
@[direct_array_access]
fn (mut p JParser) number() !u32 {
	start := p.pos
	n := p.src.len
	mut i := start
	if p.src[i] == `-` {
		i++
	}
	if i >= n || !is_digit(p.src[i]) {
		return error('a number was expected at ${start}')
	}
	if p.src[i] == `0` {
		i++
	} else {
		for i < n && is_digit(p.src[i]) {
			i++
		}
	}
	if i < n && p.src[i] == `.` {
		i++
		if i >= n || !is_digit(p.src[i]) {
			return error('a fraction was expected at ${i}')
		}
		for i < n && is_digit(p.src[i]) {
			i++
		}
	}
	if i < n && (p.src[i] == `e` || p.src[i] == `E`) {
		i++
		if i < n && (p.src[i] == `+` || p.src[i] == `-`) {
			i++
		}
		if i >= n || !is_digit(p.src[i]) {
			return error('an exponent was expected at ${i}')
		}
		for i < n && is_digit(p.src[i]) {
			i++
		}
	}
	p.pos = i
	return p.add(JNode{
		kind: .number
		off:  u32(start)
		n:    u32(i - start)
	})
}

// reorder reverses every array at every depth and rotates it right by `k` mod its
// length, which is each side of the cut reversed in place. An array's items are
// indices in `kids`, so this swaps four-byte numbers and never touches a value.
fn (mut d JDoc) reorder(k i64) {
	d.reorder_at(d.root, k)
}

fn (mut d JDoc) reorder_at(idx u32, k i64) {
	node := d.nodes[idx]
	match node.kind {
		.array {
			for j in 0 .. node.n {
				d.reorder_at(d.kids[node.off + j], k)
			}
			if node.n > 1 {
				mut r := int(k % i64(node.n))
				if r < 0 {
					r += int(node.n)
				}
				d.reverse(node.off, node.off + u32(r))
				d.reverse(node.off + u32(r), node.off + node.n)
			}
		}
		.object {
			for j in 0 .. node.n {
				d.reorder_at(d.kids[node.off + 2 * j + 1], k)
			}
		}
		else {}
	}
}

// reverse reverses the indices in `kids[from..to]`. An empty range is the common
// case: the cut of a rotation is at either end more often than not.
@[direct_array_access]
fn (mut d JDoc) reverse(from u32, to u32) {
	if to <= from {
		return
	}
	mut i := from
	mut j := to - 1
	for i < j {
		d.kids[i], d.kids[j] = d.kids[j], d.kids[i]
		i++
		j--
	}
}

// Out is the buffer a document is written into. It is a plain array rather than a
// `strings.Builder` because the builder copies everything it holds when it hands
// out the string, which for a document is the whole body a second time.
struct Out {
mut:
	buf []u8
}

@[inline]
fn (mut o Out) put(b u8) {
	if o.buf.len >= o.buf.cap {
		o.buf.ensure_cap(o.buf.len + 256)
	}
	unsafe {
		(&u8(o.buf.data))[o.buf.len] = b
		o.buf.len++
	}
}

@[inline]
fn (mut o Out) put_ptr(p &u8, n int) {
	if n <= 0 {
		return
	}
	if o.buf.cap - o.buf.len < n {
		o.buf.ensure_cap(o.buf.len + n)
	}
	unsafe {
		vmemcpy(&u8(o.buf.data) + o.buf.len, p, n)
		o.buf.len += n
	}
}

@[inline]
fn (mut o Out) put_str(s string) {
	o.put_ptr(s.str, s.len)
}

// encode writes the document back as JSON. `reorder` must have run on it: the
// arrays are already in the order the answer carries.
fn (d JDoc) encode() string {
	mut o := Out{
		// A character an escape spells can grow to six bytes, so the source length
		// is a lower bound; the buffer grows if a document is mostly escapes.
		buf: []u8{cap: d.src.len + 32}
	}
	d.write_node(mut o, d.root)
	return o.buf.bytestr()
}

@[direct_array_access]
fn (d JDoc) write_node(mut o Out, idx u32) {
	node := d.nodes[idx]
	match node.kind {
		.null {
			o.put_str('null')
		}
		.boolean {
			o.put_str(if node.flag { 'true' } else { 'false' })
		}
		.number {
			o.put_ptr(unsafe { &u8(d.src.data) + node.off }, int(node.n))
		}
		.string {
			if node.flag {
				d.write_string(mut o, unsafe { &u8(d.strs.data) + node.off }, int(node.n))
			} else {
				// A string the parser left alone holds no quote, no backslash and
				// no control byte, so it needs no escaping.
				o.put(`"`)
				o.put_ptr(unsafe { &u8(d.src.data) + node.off }, int(node.n))
				o.put(`"`)
			}
		}
		.array {
			o.put(`[`)
			for j in 0 .. node.n {
				if j > 0 {
					o.put(`,`)
				}
				d.write_node(mut o, d.kids[node.off + j])
			}
			o.put(`]`)
		}
		.object {
			o.put(`{`)
			for j in 0 .. node.n {
				if j > 0 {
					o.put(`,`)
				}
				key := d.nodes[d.kids[node.off + 2 * j]]
				if key.flag {
					d.write_string(mut o, unsafe { &u8(d.strs.data) + key.off }, int(key.n))
				} else {
					o.put(`"`)
					o.put_ptr(unsafe { &u8(d.src.data) + key.off }, int(key.n))
					o.put(`"`)
				}
				o.put(`:`)
				d.write_node(mut o, d.kids[node.off + 2 * j + 1])
			}
			o.put(`}`)
		}
	}
}

// write_string writes a decoded string with the escapes JSON requires and none
// besides, so a decoded character goes out as itself.
@[direct_array_access]
fn (d JDoc) write_string(mut o Out, p &u8, n int) {
	o.put(`"`)
	mut run := 0
	mut i := 0
	for i < n {
		c := unsafe { p[i] }
		if c != `"` && c != `\\` && c >= 0x20 {
			i++
			continue
		}
		o.put_ptr(unsafe { p + run }, i - run)
		run = i + 1
		o.put(`\\`)
		match c {
			`"` { o.put(`"`) }
			`\\` { o.put(`\\`) }
			`\n` { o.put(`n`) }
			`\r` { o.put(`r`) }
			`\t` { o.put(`t`) }
			0x08 { o.put(`b`) }
			0x0c { o.put(`f`) }
			else {
				o.put_str('u00')
				o.put(hex_digit(c >> 4))
				o.put(hex_digit(c & 0xf))
			}
		}
		i++
	}
	o.put_ptr(unsafe { p + run }, n - run)
	o.put(`"`)
}

fn hex_digit(v u8) u8 {
	return if v < 10 { `0` + v } else { `a` + (v - 10) }
}

// json_route_post answers `POST /json?k=<k>`: the document comes back with every
// array reversed and rotated right by `k`. A body that is not JSON is a 400,
// which is what the arena's strictness suite expects.
fn json_route_post(mut c vix.Ctx) ! {
	k := qint(c.req.query('k'))
	body := c.req.body_str() or { '' }
	// A view of the body's bytes, not a copy: the tape points into it for every
	// number and every string without an escape, and the body lives until the
	// response is written.
	src := unsafe { body.str.vbytes(body.len) }
	mut doc := parse_json(src) or {
		c.resp.status(400)
		c.resp.text('the body is not a JSON document')
		return
	}
	doc.reorder(k)
	c.resp.text(doc.encode())
	c.resp.set_header(.content_type, content_type_json)!
}
