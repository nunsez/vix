module jsondoc

// A dynamic JSON document: a body of unknown structure is parsed into a flat
// tape, read or changed through `Value`, and written back. Every string is
// decoded and every number's text is copied into the document while parsing, so
// the document owns its values and `encode` reads nothing from the input bytes.
// Numbers keep the exact text they arrived in, so `1.0` is written back as `1.0`
// and `1` as `1`; strings are re-escaped only where JSON requires it.
//
// The tape is three flat arrays: a node per value, the child indices of every
// container, and the owned bytes of strings and numbers. Reordering an array
// swaps indices and never values, so a document is transformed without copying
// any value, and writing it is one walk of the tape.
//
//	doc := jsondoc.parse('{"a":[1,2.0]}'.bytes())!
//	root := doc.root()
//	root.at(0).swap(0, 1)
//	out := doc.encode() // {"a":[2.0,1]}
import math.bits

// max_depth bounds the nesting the parser accepts. A document deeper than this
// is refused with an error rather than allowed to grow the stack.
const max_depth = 128

// Kind is the JSON type of a document value.
pub enum Kind as u8 {
	null
	boolean
	number
	string
	array
	object
}

// Node is one JSON value. `off` and `n` are the span of a number or a string in
// `strs`, or the run of its children in `kids`.
struct Node {
mut:
	kind Kind
	// flag is a boolean's value, or for a string true when its bytes need no
	// escaping.
	flag bool
	off  u32
	n    u32
}

// Doc is a parsed JSON document. It owns the bytes of every string and number,
// so the input buffer may be reused after `parse`; `encode` writes the document
// back as JSON.
pub struct Doc {
mut:
	// root is the index of the document's value. A container's node is added after
	// its children, so the root is the last node of the tape and not node zero.
	root  u32
	nodes []Node
	kids  []u32
	strs  []u8
}

// Parser is one parse: the bytes, how far into them it has read, and the tape it
// is filling.
struct Parser {
	src []u8
mut:
	pos   int
	nodes []Node
	kids  []u32
	// tmp holds the children of the containers being parsed: a container's run in
	// `kids` is only contiguous once it closes.
	tmp  []u32
	strs []u8
}

// parse reads one strict RFC 8259 JSON document and refuses anything after it.
// The returned document owns every value and does not borrow `src`.
pub fn parse(src []u8) !Doc {
	mut p := Parser{
		src:   src
		// One node per eight bytes of source and one child index per thirty-two
		// are close for the corpus: they save the growth of the tape without
		// trusting the input for more.
		nodes: []Node{cap: src.len / 8 + 16}
		kids:  []u32{cap: src.len / 32 + 8}
		tmp:   []u32{cap: 16}
	}
	p.skip_space()
	root := p.value(0)!
	p.skip_space()
	if p.pos != src.len {
		return error('trailing bytes at ${p.pos}')
	}
	return Doc{
		root:  root
		nodes: p.nodes
		kids:  p.kids
		strs:  p.strs
	}
}

@[direct_array_access; inline]
fn (mut p Parser) skip_space() {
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
fn (mut p Parser) add(node Node) u32 {
	if p.nodes.len < p.nodes.cap {
		unsafe {
			(&Node(p.nodes.data))[p.nodes.len] = node
			p.nodes.len++
		}
	} else {
		p.nodes << node
	}
	return u32(p.nodes.len - 1)
}

@[inline]
fn (mut p Parser) kid(x u32) {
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
fn (mut p Parser) value(depth int) !u32 {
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

fn (mut p Parser) literal(word string, flag bool) !u32 {
	if p.pos + word.len > p.src.len
		|| unsafe { C.memcmp(&u8(p.src.data) + p.pos, word.str, word.len) } != 0 {
		return error('a value was expected at ${p.pos}')
	}
	p.pos += word.len
	return p.add(Node{
		kind: .boolean
		flag: flag
	})
}

fn (mut p Parser) literal_null() !u32 {
	if p.pos + 4 > p.src.len
		|| unsafe { C.memcmp(&u8(p.src.data) + p.pos, c'null', 4) } != 0 {
		return error('a value was expected at ${p.pos}')
	}
	p.pos += 4
	return p.add(Node{
		kind: .null
	})
}

@[direct_array_access]
fn (mut p Parser) object(depth int) !u32 {
	if depth >= max_depth {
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
fn (mut p Parser) array(depth int) !u32 {
	if depth >= max_depth {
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
fn (mut p Parser) close(kind Kind, mark int, n u32) u32 {
	off := u32(p.kids.len)
	count := p.tmp.len - mark
	if count > 0 {
		unsafe {
			p.kids.push_many(&u32(p.tmp.data) + mark, count)
			p.tmp.len = mark
		}
	}
	return p.add(Node{
		kind: kind
		off:  off
		n:    n
	})
}

// own copies `src[from..to]` into `strs` and returns its span there.
@[direct_array_access]
fn (mut p Parser) own(from int, to int) (u32, u32) {
	off := p.strs.len
	n := to - from
	if n > 0 {
		need := off + n
		if p.strs.cap < need {
			unsafe { p.strs.grow_cap(need - p.strs.cap) }
		}
		unsafe {
			vmemcpy(&u8(p.strs.data) + off, &u8(p.src.data) + from, n)
			p.strs.len = need
		}
	}
	return u32(off), u32(n)
}

// string_node parses a string value. A string without escapes is copied into
// `strs` as it is; one with escapes is decoded into `strs`.
fn (mut p Parser) string_node() !u32 {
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
			off, n := p.own(start, i)
			return p.add(Node{
				kind: .string
				flag: true
				off:  off
				n:    n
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
fn (mut p Parser) string_escaped(start int, from int) !u32 {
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
			return p.add(Node{
				kind: .string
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
fn (p &Parser) hex4(at int) !u32 {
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

// number checks the grammar of a number and copies its text into `strs`. Nothing
// is converted: the literal goes back exactly as it arrived, which is what the
// checker compares.
@[direct_array_access]
fn (mut p Parser) number() !u32 {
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
	off, count := p.own(start, i)
	return p.add(Node{
		kind: .number
		off:  off
		n:    count
	})
}

// Value is one value of a parsed document. It is valid until the document is
// encoded or parsed again; string views into it are valid while the document is.
pub struct Value {
	doc &Doc = unsafe { nil }
	idx u32
}

// root is the document's top-level value.
pub fn (d &Doc) root() Value {
	return Value{
		doc: d
		idx: d.root
	}
}

@[inline]
fn (v Value) node() &Node {
	return unsafe { &Node(v.doc.nodes.data) + v.idx }
}

// kind is the JSON type of the value.
pub fn (v Value) kind() Kind {
	return v.node().kind
}

// len is the number of items of an array, members of an object or bytes of a
// string; 0 for any other kind.
pub fn (v Value) len() int {
	n := v.node()
	return match n.kind {
		.array, .object, .string { int(n.n) }
		else { 0 }
	}
}

// at is item `i` of an array; `i` must be below `len`.
pub fn (v Value) at(i int) Value {
	n := v.node()
	if n.kind != .array || i < 0 || i >= int(n.n) {
		panic('jsondoc: at(${i}) on a ${n.kind} of ${n.n}')
	}
	return Value{
		doc: v.doc
		idx: v.doc.kids[n.off + u32(i)]
	}
}

// key is the name of member `i` of an object; `i` must be below `len`.
pub fn (v Value) key(i int) string {
	n := v.node()
	if n.kind != .object || i < 0 || i >= int(n.n) {
		panic('jsondoc: key(${i}) on a ${n.kind} of ${n.n}')
	}
	k := v.doc.nodes[v.doc.kids[n.off + 2 * u32(i)]]
	return unsafe { tos(&u8(v.doc.strs.data) + k.off, int(k.n)) }
}

// value is the value of member `i` of an object; `i` must be below `len`.
pub fn (v Value) value(i int) Value {
	n := v.node()
	if n.kind != .object || i < 0 || i >= int(n.n) {
		panic('jsondoc: value(${i}) on a ${n.kind} of ${n.n}')
	}
	return Value{
		doc: v.doc
		idx: v.doc.kids[n.off + 2 * u32(i) + 1]
	}
}

// swap exchanges items `i` and `j` of an array; both must be below `len`.
pub fn (mut v Value) swap(i int, j int) {
	n := v.node()
	if n.kind != .array || i < 0 || i >= int(n.n) || j < 0 || j >= int(n.n) {
		panic('jsondoc: swap(${i}, ${j}) on a ${n.kind} of ${n.n}')
	}
	d := v.doc
	a := n.off + u32(i)
	b := n.off + u32(j)
	unsafe {
		tmp := (&u32(d.kids.data))[a]
		(&u32(d.kids.data))[a] = (&u32(d.kids.data))[b]
		(&u32(d.kids.data))[b] = tmp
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

// encode writes the document back as JSON, keeping each number's original text
// and escaping decoded strings only where JSON requires it.
pub fn (d &Doc) encode() string {
	mut o := Out{
		// A character an escape spells can grow to six bytes, so the owned bytes
		// are a lower bound; the buffer grows if a document is mostly escapes.
		buf: []u8{cap: d.strs.len * 2 + d.nodes.len * 4 + 32}
	}
	d.write_node(mut o, d.root)
	return o.buf.bytestr()
}

@[direct_array_access]
fn (d &Doc) write_node(mut o Out, idx u32) {
	node := d.nodes[idx]
	match node.kind {
		.null {
			o.put_str('null')
		}
		.boolean {
			o.put_str(if node.flag { 'true' } else { 'false' })
		}
		.number {
			o.put_ptr(unsafe { &u8(d.strs.data) + node.off }, int(node.n))
		}
		.string {
			if node.flag {
				o.put(`"`)
				o.put_ptr(unsafe { &u8(d.strs.data) + node.off }, int(node.n))
				o.put(`"`)
			} else {
				d.write_string(mut o, unsafe { &u8(d.strs.data) + node.off }, int(node.n))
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
					o.put(`"`)
					o.put_ptr(unsafe { &u8(d.strs.data) + key.off }, int(key.n))
					o.put(`"`)
				} else {
					d.write_string(mut o, unsafe { &u8(d.strs.data) + key.off }, int(key.n))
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
fn (d &Doc) write_string(mut o Out, p &u8, n int) {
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
