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
//
// A Doc keeps its buffers between parses: call `Doc.parse` on the same value
// (for example one registered with `App.scratch`) and `Doc.encode_append` into
// the response buffer to parse and write a document without allocating once the
// capacities have grown. `reset` clears the document and keeps the buffers.
pub struct Doc {
mut:
	// root is the index of the document's value. A container's node is added after
	// its children, so the root is the last node of the tape and not node zero.
	root u32
	// enc_len is the exact number of bytes `write_node` writes for this document;
	// parsing computes it, so `encode_append` reserves once and writes unchecked.
	enc_len int
	nodes   []Node
	kids    []u32
	// tmp holds the children of the containers being parsed: a container's run in
	// `kids` is only contiguous once it closes.
	tmp  []u32
	strs []u8
	// src and pos are the parser's cursor while a parse is running; src is
	// released when the parse ends, so the document never borrows request bytes.
	src []u8
	pos int
}

// parse reads one strict RFC 8259 JSON document and refuses anything after it.
// The returned document owns every value and does not borrow `src`.
pub fn parse(src []u8) !Doc {
	mut d := Doc{}
	d.parse(src)!
	return d
}

// parse reads one strict RFC 8259 JSON document into `d`, reusing its buffers,
// and refuses anything after it. On error `d` is left empty and its buffers are
// kept for the next parse.
pub fn (mut d Doc) parse(src []u8) ! {
	if d.nodes.len != 0 || d.kids.len != 0 || d.tmp.len != 0 || d.strs.len != 0 {
		d.reset()
	}
	d.root = 0
	d.enc_len = 0
	// One node per eight bytes of source and one child index per thirty-two are
	// close for the corpus: they save the growth of the tape without trusting the
	// input for more. A reused document already has its capacities.
	if d.nodes.cap == 0 {
		d.nodes = []Node{cap: src.len / 8 + 16}
	}
	if d.kids.cap == 0 {
		d.kids = []u32{cap: src.len / 32 + 8}
	}
	if d.tmp.cap == 0 {
		d.tmp = []u32{cap: 16}
	}
	d.src = src
	root := d.parse_root() or {
		d.reset()
		return err
	}
	d.root = root
	d.src = []u8{}
	d.pos = 0
}

// reset clears the document and keeps the capacities of its buffers. It
// implements the framework scratch contract, so a `Doc` can be registered with
// `App.scratch` and reused across requests.
pub fn (mut d Doc) reset() {
	d.root = 0
	d.enc_len = 0
	d.nodes.clear()
	d.kids.clear()
	d.tmp.clear()
	d.strs.clear()
	d.src = []u8{}
	d.pos = 0
}

// parse_root parses the source of one document and returns its root node.
fn (mut d Doc) parse_root() !u32 {
	d.skip_space()
	root := d.value(0)!
	d.skip_space()
	if d.pos != d.src.len {
		return error('trailing bytes at ${d.pos}')
	}
	return root
}

@[direct_array_access; inline]
fn (mut d Doc) skip_space() {
	for d.pos < d.src.len {
		c := d.src[d.pos]
		if c != ` ` && c != `\n` && c != `\r` && c != `\t` {
			return
		}
		d.pos++
	}
}

// add appends one node while there is room: `<<` is a call per value, and this is
// the hottest append in the parser.
@[inline]
fn (mut d Doc) add(node Node) u32 {
	if d.nodes.len < d.nodes.cap {
		unsafe {
			(&Node(d.nodes.data))[d.nodes.len] = node
			d.nodes.len++
		}
	} else {
		d.nodes << node
	}
	return u32(d.nodes.len - 1)
}

@[inline]
fn (mut d Doc) kid(x u32) {
	if d.tmp.len < d.tmp.cap {
		unsafe {
			(&u32(d.tmp.data))[d.tmp.len] = x
			d.tmp.len++
		}
	} else {
		d.tmp << x
	}
}

// value parses one value and returns its index on the tape.
@[direct_array_access]
fn (mut d Doc) value(depth int) !u32 {
	if d.pos >= d.src.len {
		return error('a value was expected at ${d.pos}')
	}
	return match d.src[d.pos] {
		`{` { d.object(depth)! }
		`[` { d.array(depth)! }
		`"` { d.string_node()! }
		`t` { d.literal('true', true)! }
		`f` { d.literal('false', false)! }
		`n` { d.literal_null()! }
		else {
			if d.src[d.pos] != `-` && !is_digit(d.src[d.pos]) {
				return error('a value was expected at ${d.pos}')
			}
			d.number()!
		}
	}
}

fn (mut d Doc) literal(word string, flag bool) !u32 {
	if d.pos + word.len > d.src.len
		|| unsafe { C.memcmp(&u8(d.src.data) + d.pos, word.str, word.len) } != 0 {
		return error('a value was expected at ${d.pos}')
	}
	d.pos += word.len
	d.enc_len += if flag { 4 } else { 5 }
	return d.add(Node{
		kind: .boolean
		flag: flag
	})
}

fn (mut d Doc) literal_null() !u32 {
	if d.pos + 4 > d.src.len
		|| unsafe { C.memcmp(&u8(d.src.data) + d.pos, c'null', 4) } != 0 {
		return error('a value was expected at ${d.pos}')
	}
	d.pos += 4
	d.enc_len += 4
	return d.add(Node{
		kind: .null
	})
}

@[direct_array_access]
fn (mut d Doc) object(depth int) !u32 {
	if depth >= max_depth {
		return error('nesting deeper than ${max_depth}')
	}
	d.pos++ // `{`
	mark := d.tmp.len
	d.skip_space()
	if d.pos < d.src.len && d.src[d.pos] == `}` {
		d.pos++
		return d.close(.object, mark, 0)
	}
	mut members := 0
	for {
		d.skip_space()
		if d.pos >= d.src.len || d.src[d.pos] != `"` {
			return error('a key was expected at ${d.pos}')
		}
		d.kid(d.string_node()!)
		d.skip_space()
		if d.pos >= d.src.len || d.src[d.pos] != `:` {
			return error('`:` was expected at ${d.pos}')
		}
		d.pos++
		d.skip_space()
		d.kid(d.value(depth + 1)!)
		members++
		d.skip_space()
		if d.pos >= d.src.len {
			return error('the object is not closed')
		}
		c := d.src[d.pos]
		d.pos++
		if c == `}` {
			break
		}
		if c != `,` {
			return error('`,` or `}` was expected at ${d.pos - 1}')
		}
	}
	return d.close(.object, mark, u32(members))
}

@[direct_array_access]
fn (mut d Doc) array(depth int) !u32 {
	if depth >= max_depth {
		return error('nesting deeper than ${max_depth}')
	}
	d.pos++ // `[`
	mark := d.tmp.len
	d.skip_space()
	if d.pos < d.src.len && d.src[d.pos] == `]` {
		d.pos++
		return d.close(.array, mark, 0)
	}
	for {
		d.skip_space()
		d.kid(d.value(depth + 1)!)
		d.skip_space()
		if d.pos >= d.src.len {
			return error('the array is not closed')
		}
		c := d.src[d.pos]
		d.pos++
		if c == `]` {
			break
		}
		if c != `,` {
			return error('`,` or `]` was expected at ${d.pos - 1}')
		}
	}
	return d.close(.array, mark, u32(d.tmp.len - mark))
}

// close moves the children gathered since mark into `kids` and adds the container
// that owns them.
fn (mut d Doc) close(kind Kind, mark int, n u32) u32 {
	off := u32(d.kids.len)
	count := d.tmp.len - mark
	if count > 0 {
		unsafe {
			d.kids.push_many(&u32(d.tmp.data) + mark, count)
			d.tmp.len = mark
		}
	}
	if kind == .array {
		d.enc_len += 2 + if n > 0 { int(n) - 1 } else { 0 }
	} else {
		d.enc_len += 2 + int(n) * 2 - if n > 0 { 1 } else { 0 }
	}
	return d.add(Node{
		kind: kind
		off:  off
		n:    n
	})
}

// own copies `src[from..to]` into `strs` and returns its span there.
@[direct_array_access]
fn (mut d Doc) own(from int, to int) (u32, u32) {
	off := d.strs.len
	n := to - from
	if n > 0 {
		need := off + n
		if d.strs.cap < need {
			unsafe { d.strs.grow_cap(need - d.strs.cap) }
		}
		unsafe {
			vmemcpy(&u8(d.strs.data) + off, &u8(d.src.data) + from, n)
			d.strs.len = need
		}
	}
	return u32(off), u32(n)
}

// string_node parses a string value. A string without escapes is copied into
// `strs` as it is; one with escapes is decoded into `strs`.
fn (mut d Doc) string_node() !u32 {
	d.pos++ // the opening quote
	start := d.pos
	mut i := start
	for i < d.src.len {
		for i + 8 <= d.src.len {
			m := special8(unsafe { &u8(d.src.data) + i })
			if m != 0 {
				i += bits.trailing_zeros_64(m) >> 3 // the first special byte
				break
			}
			i += 8
		}
		if i >= d.src.len {
			break
		}
		c := d.src[i]
		if c == `"` {
			d.pos = i + 1
			off, n := d.own(start, i)
			d.enc_len += int(n) + 2
			return d.add(Node{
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
	if i >= d.src.len {
		return error('the string is not closed')
	}
	return d.string_escaped(start, i)
}

// string_escaped decodes a string from its first backslash and writes the result
// into `strs`. Decoded text is never longer than its source, so the room reserved
// for the rest of the source is room for the whole string.
@[direct_array_access]
fn (mut d Doc) string_escaped(start int, from int) !u32 {
	off := d.strs.len
	need := off + d.src.len - start
	if d.strs.cap < need {
		unsafe { d.strs.grow_cap(need - d.strs.cap) }
	}
	mut i := from
	mut o := off
	mut run := start // the bytes from run to i go out in one copy
	for i < d.src.len {
		for i + 8 <= d.src.len {
			m := special8(unsafe { &u8(d.src.data) + i })
			if m != 0 {
				i += bits.trailing_zeros_64(m) >> 3
				break
			}
			i += 8
		}
		if i >= d.src.len {
			break
		}
		c := d.src[i]
		if c != `"` && c != `\\` && c >= 0x20 {
			i++
			continue
		}
		unsafe {
			vmemcpy(&u8(d.strs.data) + o, &u8(d.src.data) + run, i - run)
		}
		o += i - run
		if c == `"` {
			d.pos = i + 1
			unsafe {
				d.strs.len = o
			}
			d.enc_len += escaped_len(unsafe { &u8(d.strs.data) + off }, o - off)
			return d.add(Node{
				kind: .string
				off:  u32(off)
				n:    u32(o - off)
			})
		}
		if c < 0x20 {
			return error('a control character in a string at ${i}')
		}
		if i + 1 >= d.src.len {
			break
		}
		e := d.src[i + 1]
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
				mut cp := d.hex4(i)!
				i += 4
				if cp >= 0xdc00 && cp <= 0xdfff {
					return error('a lone surrogate at ${i}')
				}
				if cp >= 0xd800 && cp <= 0xdbff {
					// A high surrogate is only valid as the first half of a pair.
					if i + 1 >= d.src.len || d.src[i] != `\\` || d.src[i + 1] != `u` {
						return error('a lone surrogate at ${i}')
					}
					lo := d.hex4(i + 2)!
					if lo < 0xdc00 || lo > 0xdfff {
						return error('a lone surrogate at ${i}`')
					}
					i += 6
					cp = 0x10000 + (cp - 0xd800) * 1024 + (lo - 0xdc00)
				}
				o += utf8_to(unsafe { &u8(d.strs.data) }, o, cp)
				run = i
				continue
			}
			else { return error('an unknown escape at ${i}') }
		}
		unsafe {
			(&u8(d.strs.data))[o] = b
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
fn (d &Doc) hex4(at int) !u32 {
	if at + 4 > d.src.len {
		return error('a short \\u escape at ${at}')
	}
	mut cp := u32(0)
	for k in at .. at + 4 {
		c := d.src[k]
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
fn (mut d Doc) number() !u32 {
	start := d.pos
	n := d.src.len
	mut i := start
	if d.src[i] == `-` {
		i++
	}
	if i >= n || !is_digit(d.src[i]) {
		return error('a number was expected at ${start}')
	}
	if d.src[i] == `0` {
		i++
	} else {
		for i < n && is_digit(d.src[i]) {
			i++
		}
	}
	if i < n && d.src[i] == `.` {
		i++
		if i >= n || !is_digit(d.src[i]) {
			return error('a fraction was expected at ${i}')
		}
		for i < n && is_digit(d.src[i]) {
			i++
		}
	}
	if i < n && (d.src[i] == `e` || d.src[i] == `E`) {
		i++
		if i < n && (d.src[i] == `+` || d.src[i] == `-`) {
			i++
		}
		if i >= n || !is_digit(d.src[i]) {
			return error('an exponent was expected at ${i}')
		}
		for i < n && is_digit(d.src[i]) {
			i++
		}
	}
	d.pos = i
	off, count := d.own(start, i)
	d.enc_len += int(count)
	return d.add(Node{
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

// root is the document's top-level value. Calling it on an empty or failed
// document panics.
pub fn (d &Doc) root() Value {
	if d.nodes.len == 0 {
		panic('jsondoc: the document is empty')
	}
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

// out_byte and out_ptr append into a buffer whose capacity was reserved by
// `encoded_len`, so they write without checking the capacity. The buffer is a
// plain slice rather than a `strings.Builder` because the builder copies
// everything it holds when it hands out the string, which for a document is the
// whole body a second time.
@[inline]
fn out_byte(mut out []u8, b u8) {
	unsafe {
		(&u8(out.data))[out.len] = b
		out.len++
	}
}

@[inline]
fn out_ptr(mut out []u8, p &u8, n int) {
	if n <= 0 {
		return
	}
	unsafe {
		vmemcpy(&u8(out.data) + out.len, p, n)
		out.len += n
	}
}

@[inline]
fn out_str(mut out []u8, s string) {
	out_ptr(mut out, s.str, s.len)
}

// encode writes the document back as JSON into a new string, keeping each
// number's original text and escaping decoded strings only where JSON requires
// it. It allocates the output; a handler that writes into a reusable buffer uses
// `Doc.encode_append`.
pub fn (d &Doc) encode() string {
	mut out := []u8{}
	d.encode_append(mut out)
	return out.bytestr()
}

// encode_append appends the document as JSON to `out`, keeping each number's
// original text and escaping decoded strings only where JSON requires it. The
// buffer is reused across calls, so writing into `Response.body_buf` costs no
// allocation once it has grown. An empty document appends nothing.
pub fn (d &Doc) encode_append(mut out []u8) {
	if d.nodes.len == 0 {
		return
	}
	need := d.enc_len
	if out.cap - out.len < need {
		out.ensure_cap(out.len + need)
	}
	d.write_node(mut out, d.root)
}

// escaped_len is the encoded length of a decoded string's bytes, including the
// surrounding quotes. Decoded text is written with the escapes `write_string`
// requires, so each special byte takes two bytes or six for a control escape.
fn escaped_len(p &u8, n int) int {
	mut total := n + 2
	for i in 0 .. n {
		c := unsafe { p[i] }
		if c == `"` || c == `\\` || c < 0x20 {
			total += match c {
				`"`, `\\`, `\n`, `\r`, `\t`, 0x08, 0x0c { 1 }
				else { 5 }
			}
		}
	}
	return total
}

@[direct_array_access]
fn (d &Doc) write_node(mut out []u8, idx u32) {
	node := d.nodes[idx]
	match node.kind {
		.null {
			out_str(mut out, 'null')
		}
		.boolean {
			out_str(mut out, if node.flag { 'true' } else { 'false' })
		}
		.number {
			out_ptr(mut out, unsafe { &u8(d.strs.data) + node.off }, int(node.n))
		}
		.string {
			if node.flag {
				out_byte(mut out, `"`)
				out_ptr(mut out, unsafe { &u8(d.strs.data) + node.off }, int(node.n))
				out_byte(mut out, `"`)
			} else {
				d.write_string(mut out, unsafe { &u8(d.strs.data) + node.off }, int(node.n))
			}
		}
		.array {
			out_byte(mut out, `[`)
			for j in 0 .. node.n {
				if j > 0 {
					out_byte(mut out, `,`)
				}
				d.write_node(mut out, d.kids[node.off + j])
			}
			out_byte(mut out, `]`)
		}
		.object {
			out_byte(mut out, `{`)
			for j in 0 .. node.n {
				if j > 0 {
					out_byte(mut out, `,`)
				}
				key := d.nodes[d.kids[node.off + 2 * j]]
				if key.flag {
					out_byte(mut out, `"`)
					out_ptr(mut out, unsafe { &u8(d.strs.data) + key.off }, int(key.n))
					out_byte(mut out, `"`)
				} else {
					d.write_string(mut out, unsafe { &u8(d.strs.data) + key.off }, int(key.n))
				}
				out_byte(mut out, `:`)
				d.write_node(mut out, d.kids[node.off + 2 * j + 1])
			}
			out_byte(mut out, `}`)
		}
	}
}

// write_string writes a decoded string with the escapes JSON requires and none
// besides, so a decoded character goes out as itself.
@[direct_array_access]
fn (d &Doc) write_string(mut out []u8, p &u8, n int) {
	out_byte(mut out, `"`)
	mut run := 0
	mut i := 0
	for i < n {
		c := unsafe { p[i] }
		if c != `"` && c != `\\` && c >= 0x20 {
			i++
			continue
		}
		out_ptr(mut out, unsafe { p + run }, i - run)
		run = i + 1
		out_byte(mut out, `\\`)
		match c {
			`"` { out_byte(mut out, `"`) }
			`\\` { out_byte(mut out, `\\`) }
			`\n` { out_byte(mut out, `n`) }
			`\r` { out_byte(mut out, `r`) }
			`\t` { out_byte(mut out, `t`) }
			0x08 { out_byte(mut out, `b`) }
			0x0c { out_byte(mut out, `f`) }
			else {
				out_str(mut out, 'u00')
				out_byte(mut out, hex_digit(c >> 4))
				out_byte(mut out, hex_digit(c & 0xf))
			}
		}
		i++
	}
	out_ptr(mut out, unsafe { p + run }, n - run)
	out_byte(mut out, `"`)
}

fn hex_digit(v u8) u8 {
	return if v < 10 { `0` + v } else { `a` + (v - 10) }
}
