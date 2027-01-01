module gzip

import math.bits

// max_chunk is the largest number of input bytes a single DEFLATE block carries.
const max_chunk = 65534

// window_size is the maximum LZ77 back-reference distance.
const window_size = 32768

const min_match = 4
const max_match = 258
const max_hash_bits = 15
const max_hash_size = 1 << max_hash_bits

const len_base = [29]u16([3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51,
	59, 67, 83, 99, 115, 131, 163, 195, 227, 258])

const len_extra = [29]u8([0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4,
	4, 5, 5, 5, 5, 0])

const dist_base = [30]u16([1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385,
	513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577])

const dist_extra = [30]u8([0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10,
	10, 11, 11, 12, 12, 13, 13])

const cl_order = [19]u8([16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15])

struct LevelConfig {
	search_depth int
	nice         int
	lazy         int
	good         int
	max_insert   int
}

struct BitWriter {
mut:
	op  &u8 = unsafe { nil }
	buf u64
	cnt int
}

@[inline]
fn (mut w BitWriter) put(v u32, n int) {
	if n == 0 {
		return
	}
	w.buf |= u64(v) << u64(w.cnt)
	w.cnt += n
	if w.cnt >= 32 {
		unsafe {
			mut p := w.op
			p[0] = u8(w.buf)
			p[1] = u8(w.buf >> 8)
			p[2] = u8(w.buf >> 16)
			p[3] = u8(w.buf >> 24)
			w.op = p + 4
		}
		w.buf >>= 32
		w.cnt -= 32
	}
}

fn (mut w BitWriter) flush() {
	unsafe {
		mut p := w.op
		for w.cnt > 0 {
			*p = u8(w.buf)
			p++
			w.buf >>= 8
			w.cnt -= 8
		}
		w.op = p
	}
	w.buf = 0
	w.cnt = 0
}

// Deflater holds the reusable tables of one independent RFC 1951/1952 encoder.
// gzip_into resets the stream state on every call; the tables keep their
// capacity across requests.
struct Deflater {
mut:
	level           int
	head            []u16
	prev            []u16
	seq             []u32
	lit_freq        []u32
	dist_freq       []u32
	lit_len         []u8
	dist_len        []u8
	cl_freq         []u32
	cl_len          []u8
	lit_code        []u16
	dist_code       []u16
	cl_code         []u16
	fixed_lit_len   []u8
	fixed_lit_code  []u16
	fixed_dist_code []u16
	all_len         []u8
	rle             []u16
	nrle            int
	keys            []u32
	tmp_keys        []u32
	sort_count      []int
	huff_a          []u32
	canon_count     []u16
	canon_next      []u16
	rev8            []u8
	len_sym         []u8
	dist_sym        []u8
	crc_table       []u32
	w               BitWriter
}

fn Deflater.new(level int) &Deflater {
	mut d := &Deflater{
		level:           level
		head:            []u16{len: max_hash_size}
		prev:            []u16{len: max_chunk}
		seq:             []u32{len: max_chunk}
		lit_freq:        []u32{len: 286}
		dist_freq:       []u32{len: 30}
		lit_len:         []u8{len: 286}
		dist_len:        []u8{len: 30}
		cl_freq:         []u32{len: 19}
		cl_len:          []u8{len: 19}
		lit_code:        []u16{len: 286}
		dist_code:       []u16{len: 30}
		cl_code:         []u16{len: 19}
		fixed_lit_len:   []u8{len: 288}
		fixed_lit_code:  []u16{len: 288}
		fixed_dist_code: []u16{len: 32}
		all_len:         []u8{len: 316}
		rle:             []u16{len: 320}
		keys:            []u32{len: 288}
		tmp_keys:        []u32{len: 288}
		sort_count:      []int{len: 257}
		huff_a:          []u32{len: 288}
		canon_count:     []u16{len: 16}
		canon_next:      []u16{len: 16}
		rev8:            []u8{len: 256}
		len_sym:         []u8{len: 259}
		dist_sym:        []u8{len: window_size + 1}
		crc_table:       []u32{len: 4096}
	}
	d.init_tables()
	return d
}

fn (mut d Deflater) init_tables() {
	for v in 0 .. 256 {
		mut r := u8(0)
		for b in 0 .. 8 {
			r |= u8(((v >> b) & 1) << (7 - b))
		}
		d.rev8[v] = r
	}
	for lc in 0 .. 29 {
		base := int(len_base[lc])
		width := 1 << int(len_extra[lc])
		if lc == 28 {
			d.len_sym[258] = u8(lc)
		} else {
			for off in 0 .. width {
				d.len_sym[base + off] = u8(lc)
			}
		}
	}
	for dc in 0 .. 30 {
		base := int(dist_base[dc])
		width := 1 << int(dist_extra[dc])
		for off in 0 .. width {
			idx := base + off
			if idx <= window_size {
				d.dist_sym[idx] = u8(dc)
			}
		}
	}
	for sym in 0 .. 288 {
		d.fixed_lit_len[sym] = if sym <= 143 {
			u8(8)
		} else if sym <= 255 {
			u8(9)
		} else if sym <= 279 {
			u8(7)
		} else {
			u8(8)
		}
	}
	canonical(d.fixed_lit_len, 288, mut d.fixed_lit_code, mut d.canon_count, mut d.canon_next,
		d.rev8)
	for sym in 0 .. 32 {
		d.fixed_dist_code[sym] = reverse_bits(u32(sym), 5)
	}
	for i in 0 .. 256 {
		mut c := u32(i)
		for _ in 0 .. 8 {
			if c & 1 != 0 {
				c = u32(0xedb88320) ^ (c >> 1)
			} else {
				c >>= 1
			}
		}
		d.crc_table[i] = c
	}
	for n in 1 .. 16 {
		for i in 0 .. 256 {
			prev := d.crc_table[(n - 1) * 256 + i]
			d.crc_table[n * 256 + i] = (prev >> 8) ^ d.crc_table[int(prev & 0xff)]
		}
	}
}

fn level_config(level int) LevelConfig {
	return match level {
		1 { LevelConfig{ search_depth: 1, nice: 8, lazy: 4, good: 4, max_insert: 0 } }
		2 { LevelConfig{ search_depth: 2, nice: 16, lazy: 8, good: 4, max_insert: 2 } }
		3 { LevelConfig{ search_depth: 3, nice: 24, lazy: 12, good: 6, max_insert: 3 } }
		4 { LevelConfig{ search_depth: 4, nice: 32, lazy: 16, good: 8, max_insert: 4 } }
		5 { LevelConfig{ search_depth: 6, nice: 32, lazy: 16, good: 8, max_insert: 6 } }
		6 { LevelConfig{ search_depth: 8, nice: 48, lazy: 24, good: 12, max_insert: 8 } }
		7 { LevelConfig{ search_depth: 12, nice: 64, lazy: 32, good: 16, max_insert: 16 } }
		8 { LevelConfig{ search_depth: 24, nice: 128, lazy: 48, good: 24, max_insert: 32 } }
		else { LevelConfig{ search_depth: 64, nice: 258, lazy: 64, good: 32, max_insert: 64 } }
	}
}

@[inline]
fn reverse_bits(value u32, count int) u16 {
	mut v := value
	v = ((v & 0x55555555) << 1) | ((v >> 1) & 0x55555555)
	v = ((v & 0x33333333) << 2) | ((v >> 2) & 0x33333333)
	v = ((v & 0x0f0f0f0f) << 4) | ((v >> 4) & 0x0f0f0f0f)
	v = ((v & 0x00ff00ff) << 8) | ((v >> 8) & 0x00ff00ff)
	v = (v >> 16) | (v << 16)
	return u16(v >> u32(32 - count))
}

@[inline]
fn load_u32(p &u8) u32 {
	return unsafe { *&u32(p) }
}

@[inline]
fn load_u64(p &u8) u64 {
	return unsafe { *&u64(p) }
}

@[inline]
fn hash4(p &u8, shift int) int {
	return int((load_u32(p) * u32(0x1e35a7bd)) >> u32(shift))
}

@[inline]
fn insert(head &u16, prev &u16, src &u8, i int, shift int) {
	h := hash4(unsafe { src + i }, shift)
	unsafe {
		prev[i] = head[h]
		head[h] = u16(i + 1)
	}
}

@[inline]
fn match_len(m &u8, cur &u8, max_len int) int {
	mut l := 4
	for l + 8 <= max_len {
		x := unsafe { load_u64(m + l) ^ load_u64(cur + l) }
		if x != 0 {
			return l + bits.trailing_zeros_64(x) / 8
		}
		l += 8
	}
	for l < max_len && unsafe { m[l] == cur[l] } {
		l++
	}
	return l
}

@[direct_array_access; inline]
fn find(head &u16, prev &u16, src &u8, n int, i int, shift int, depth_max int, cfg LevelConfig) (int, int) {
	h := hash4(unsafe { src + i }, shift)
	mut cand := 0
	unsafe {
		cand = int(head[h])
		prev[i] = u16(cand)
		head[h] = u16(i + 1)
	}
	max_len := if n - i < max_match { n - i } else { max_match }
	cur := unsafe { src + i }
	first := load_u32(cur)
	mut best := min_match - 1
	mut best_dist := 0
	mut depth := depth_max
	for cand > 0 && depth > 0 {
		c := cand - 1
		dist := i - c
		if dist > window_size {
			break
		}
		m := unsafe { src + c }
		if unsafe { m[best] == cur[best] } && load_u32(m) == first {
			l := match_len(m, cur, max_len)
			if l > best {
				best = l
				best_dist = dist
				if l >= cfg.nice || l >= max_len {
					break
				}
			}
		}
		cand = int(unsafe { prev[c] })
		depth--
	}
	if best < min_match {
		return 0, 0
	}
	return best, best_dist
}

@[direct_array_access]
fn (mut d Deflater) tokenize(src &u8, n int, cfg LevelConfig) int {
	head := unsafe { &u16(d.head.data) }
	prev := unsafe { &u16(d.prev.data) }
	seq := unsafe { &u32(d.seq.data) }
	mut lf := unsafe { &u32(d.lit_freq.data) }
	mut df := unsafe { &u32(d.dist_freq.data) }
	mut hb := 10
	for hb < max_hash_bits && (1 << hb) < n {
		hb++
	}
	unsafe { vmemset(head, 0, (1 << hb) * 2) }
	unsafe {
		vmemset(lf, 0, 286 * 4)
		vmemset(df, 0, 30 * 4)
	}
	shift := 32 - hb
	mut ns := 0
	mut ins := 0
	limit := n - min_match
	mut i := 0
	for i < n {
		if i > limit {
			c := unsafe { src[i] }
			unsafe {
				lf[c]++
				seq[ns] = c
			}
			ns++
			i++
			continue
		}
		for ins < i {
			insert(head, prev, src, ins, shift)
			ins++
		}
		mut len, mut dist := find(head, prev, src, n, i, shift, cfg.search_depth, cfg)
		ins = i + 1
		if len < min_match {
			c := unsafe { src[i] }
			unsafe {
				lf[c]++
				seq[ns] = c
			}
			ns++
			i++
			continue
		}
		for len < cfg.lazy && i + 1 <= limit {
			depth := if len >= cfg.good { cfg.search_depth / 4 } else { cfg.search_depth }
			len2, dist2 := find(head, prev, src, n, i + 1, shift, depth, cfg)
			ins = i + 2
			if len2 <= len {
				break
			}
			c := unsafe { src[i] }
			unsafe {
				lf[c]++
				seq[ns] = c
			}
			ns++
			i++
			len = len2
			dist = dist2
		}
		ds := int(d.dist_sym[dist])
		ls := int(d.len_sym[len])
		unsafe {
			lf[257 + ls]++
			df[ds]++
			seq[ns] = u32(1) << 31 | u32(ds) << 25 | u32(len) << 16 | u32(dist)
		}
		ns++
		i += len
		if len > cfg.max_insert {
			ins = i
		}
	}
	d.lit_freq[256] = 1
	return ns
}

@[direct_array_access]
fn sort_keys(mut keys []u32, m int, mut tmp []u32, mut count []int) {
	if m <= 24 {
		for k in 1 .. m {
			v := keys[k]
			mut j := k
			for j > 0 && keys[j - 1] > v {
				keys[j] = keys[j - 1]
				j--
			}
			keys[j] = v
		}
		return
	}
	mut top := u32(0)
	for k in 0 .. m {
		top |= keys[k]
	}
	mut shift := u32(9)
	for shift < 32 && (top >> shift) != 0 {
		for b in 0 .. 257 {
			count[b] = 0
		}
		for k in 0 .. m {
			count[int((keys[k] >> shift) & 0xff) + 1]++
		}
		for b in 1 .. 257 {
			count[b] += count[b - 1]
		}
		for k in 0 .. m {
			b := int((keys[k] >> shift) & 0xff)
			tmp[count[b]] = keys[k]
			count[b]++
		}
		for k in 0 .. m {
			keys[k] = tmp[k]
		}
		shift += 8
	}
}

@[direct_array_access]
fn huff_lengths(mut keys []u32, freq []u32, n int, max_bits int, mut lens []u8, mut tmp []u32,
	mut count []int, mut a []u32) {
	mut m := 0
	for s in 0 .. n {
		lens[s] = 0
		f := freq[s]
		if f != 0 {
			keys[m] = f << 9 | u32(s)
			m++
		}
	}
	if m < 2 {
		used := if m == 1 { int(keys[0] & 0x1ff) } else { 0 }
		other := if used == 0 { 1 } else { 0 }
		lens[used] = 1
		lens[other] = 1
		return
	}
	sort_keys(mut keys, m, mut tmp, mut count)
	for k in 0 .. m {
		a[k] = keys[k] >> 9
	}
	a[0] += a[1]
	mut root := 0
	mut leaf := 2
	for next in 1 .. m - 1 {
		if leaf >= m || a[root] < a[leaf] {
			a[next] = a[root]
			a[root] = u32(next)
			root++
		} else {
			a[next] = a[leaf]
			leaf++
		}
		if leaf >= m || (root < next && a[root] < a[leaf]) {
			a[next] += a[root]
			a[root] = u32(next)
			root++
		} else {
			a[next] += a[leaf]
			leaf++
		}
	}
	a[m - 2] = 0
	for next := m - 3; next >= 0; next-- {
		a[next] = a[a[next]] + 1
	}
	mut avail := 1
	mut used := 0
	mut depth := u32(0)
	mut rt := m - 2
	mut nx := m - 1
	for avail > 0 {
		for rt >= 0 && a[rt] == depth {
			used++
			rt--
		}
		for avail > used {
			a[nx] = depth
			nx--
			avail--
		}
		avail = 2 * used
		depth++
		used = 0
	}
	for k in 0 .. 16 {
		count[k] = 0
	}
	mut overflow := 0
	for k in 0 .. m {
		mut l := int(a[k])
		if l > max_bits {
			l = max_bits
			overflow++
		}
		count[l]++
	}
	for overflow > 0 {
		mut b := max_bits - 1
		for count[b] == 0 {
			b--
		}
		count[b]--
		count[b + 1] += 2
		count[max_bits]--
		overflow -= 2
	}
	mut k := 0
	for l := max_bits; l >= 1; l-- {
		for _ in 0 .. count[l] {
			lens[int(keys[k] & 0x1ff)] = u8(l)
			k++
		}
	}
}

@[direct_array_access]
fn canonical(lens []u8, n int, mut codes []u16, mut count []u16, mut next []u16, rev8 []u8) {
	for b in 0 .. 16 {
		count[b] = 0
	}
	for s in 0 .. n {
		count[lens[s]]++
	}
	count[0] = 0
	mut code := u16(0)
	for b in 1 .. 16 {
		code = (code + count[b - 1]) << 1
		next[b] = code
	}
	for s in 0 .. n {
		l := lens[s]
		if l == 0 {
			codes[s] = 0
			continue
		}
		c := next[l]
		next[l]++
		r := (u16(rev8[c & 0xff]) << 8 | u16(rev8[c >> 8])) >> u32(16 - int(l))
		codes[s] = r
	}
}

@[direct_array_access]
fn (mut d Deflater) rle_lengths(n int) {
	d.nrle = 0
	mut i := 0
	for i < n {
		l := d.all_len[i]
		mut run := 1
		for i + run < n && d.all_len[i + run] == l {
			run++
		}
		i += run
		if l == 0 {
			for run >= 11 {
				r := if run > 138 { 138 } else { run }
				d.rle[d.nrle] = u16(18) | u16(r - 11) << 5
				d.nrle++
				run -= r
			}
			if run >= 3 {
				d.rle[d.nrle] = u16(17) | u16(run - 3) << 5
				d.nrle++
				run = 0
			}
		} else {
			d.rle[d.nrle] = l
			d.nrle++
			run--
			for run >= 3 {
				r := if run > 6 { 6 } else { run }
				d.rle[d.nrle] = u16(16) | u16(r - 3) << 5
				d.nrle++
				run -= r
			}
		}
		for run > 0 {
			d.rle[d.nrle] = l
			d.nrle++
			run--
		}
	}
}

@[direct_array_access]
fn (mut d Deflater) write_tokens(mut w BitWriter, fixed bool, ns int) {
	for k in 0 .. ns {
		e := d.seq[k]
		if e >> 31 == 0 {
			if fixed {
				w.put(u32(d.fixed_lit_code[e]), int(d.fixed_lit_len[e]))
			} else {
				w.put(u32(d.lit_code[e]), int(d.lit_len[e]))
			}
			continue
		}
		length := int((e >> 16) & 0x1ff)
		ls := int(d.len_sym[length])
		sym := 257 + ls
		if fixed {
			w.put(u32(d.fixed_lit_code[sym]), int(d.fixed_lit_len[sym]))
		} else {
			w.put(u32(d.lit_code[sym]), int(d.lit_len[sym]))
		}
		eb := int(len_extra[ls])
		if eb > 0 {
			w.put(u32(length - int(len_base[ls])), eb)
		}
		dist := int(e & 0xffff)
		ds := int((e >> 25) & 31)
		if fixed {
			w.put(u32(d.fixed_dist_code[ds]), 5)
		} else {
			w.put(u32(d.dist_code[ds]), int(d.dist_len[ds]))
		}
		deb := int(dist_extra[ds])
		if deb > 0 {
			w.put(u32(dist - int(dist_base[ds])), deb)
		}
	}
	if fixed {
		w.put(u32(d.fixed_lit_code[256]), int(d.fixed_lit_len[256]))
	} else {
		w.put(u32(d.lit_code[256]), int(d.lit_len[256]))
	}
}

fn (mut d Deflater) write_stored(mut w BitWriter, src &u8, n int, final bool) {
	w.put(if final { u32(1) } else { u32(0) }, 1)
	w.put(0, 2)
	w.flush()
	unsafe {
		mut p := w.op
		p[0] = u8(n)
		p[1] = u8(n >> 8)
		nl := n ^ 0xffff
		p[2] = u8(nl)
		p[3] = u8(nl >> 8)
		if n > 0 {
			vmemcpy(p + 4, src, n)
		}
		w.op = p + 4 + n
	}
}

@[direct_array_access]
fn (mut d Deflater) write_block(src &u8, n int, ns int, last bool) {
	huff_lengths(mut d.keys, d.lit_freq, 286, 15, mut d.lit_len, mut d.tmp_keys,
		mut d.sort_count, mut d.huff_a)
	huff_lengths(mut d.keys, d.dist_freq, 30, 15, mut d.dist_len, mut d.tmp_keys,
		mut d.sort_count, mut d.huff_a)
	mut hlit := 286
	for hlit > 257 && d.lit_len[hlit - 1] == 0 {
		hlit--
	}
	mut hdist := 30
	for hdist > 1 && d.dist_len[hdist - 1] == 0 {
		hdist--
	}
	for k in 0 .. hlit {
		d.all_len[k] = d.lit_len[k]
	}
	for k in 0 .. hdist {
		d.all_len[hlit + k] = d.dist_len[k]
	}
	d.rle_lengths(hlit + hdist)
	for k in 0 .. 19 {
		d.cl_freq[k] = 0
	}
	for k in 0 .. d.nrle {
		d.cl_freq[d.rle[k] & 31]++
	}
	huff_lengths(mut d.keys, d.cl_freq, 19, 7, mut d.cl_len, mut d.tmp_keys, mut d.sort_count,
		mut d.huff_a)
	mut hclen := 19
	for hclen > 4 && d.cl_len[cl_order[hclen - 1]] == 0 {
		hclen--
	}
	mut extra := u64(0)
	for s in 0 .. 29 {
		extra += u64(d.lit_freq[257 + s]) * len_extra[s]
	}
	for s in 0 .. 30 {
		extra += u64(d.dist_freq[s]) * dist_extra[s]
	}
	mut dyn := u64(3 + 14 + 3 * hclen) + extra
	for k in 0 .. d.nrle {
		sym := int(d.rle[k] & 31)
		dyn += d.cl_len[sym]
		if sym == 16 {
			dyn += 2
		} else if sym == 17 {
			dyn += 3
		} else if sym == 18 {
			dyn += 7
		}
	}
	mut fixed := u64(3) + extra
	for s in 0 .. 144 {
		f := u64(d.lit_freq[s])
		dyn += f * d.lit_len[s]
		fixed += f * 8
	}
	for s in 144 .. 256 {
		f := u64(d.lit_freq[s])
		dyn += f * d.lit_len[s]
		fixed += f * 9
	}
	for s in 256 .. 280 {
		f := u64(d.lit_freq[s])
		dyn += f * d.lit_len[s]
		fixed += f * 7
	}
	for s in 280 .. 286 {
		f := u64(d.lit_freq[s])
		dyn += f * d.lit_len[s]
		fixed += f * 8
	}
	for s in 0 .. 30 {
		dyn += u64(d.dist_freq[s]) * d.dist_len[s]
		fixed += u64(d.dist_freq[s]) * 5
	}
	stored := u64(3 + 7 + 32) + u64(n) * 8
	bfinal := if last { u32(1) } else { u32(0) }
	mut w := d.w
	if stored <= dyn && stored <= fixed {
		d.write_stored(mut w, src, n, last)
		d.w = w
		return
	}
	if fixed <= dyn {
		w.put(bfinal | 1 << 1, 3)
		d.write_tokens(mut w, true, ns)
	} else {
		canonical(d.lit_len, 286, mut d.lit_code, mut d.canon_count, mut d.canon_next, d.rev8)
		canonical(d.dist_len, 30, mut d.dist_code, mut d.canon_count, mut d.canon_next, d.rev8)
		canonical(d.cl_len, 19, mut d.cl_code, mut d.canon_count, mut d.canon_next, d.rev8)
		w.put(bfinal | 2 << 1, 3)
		w.put(u32(hlit - 257) | u32(hdist - 1) << 5 | u32(hclen - 4) << 10, 14)
		for k in 0 .. hclen {
			w.put(u32(d.cl_len[cl_order[k]]), 3)
		}
		for k in 0 .. d.nrle {
			r := d.rle[k]
			sym := int(r & 31)
			w.put(u32(d.cl_code[sym]), int(d.cl_len[sym]))
			if sym == 16 {
				w.put(u32(r >> 5), 2)
			} else if sym == 17 {
				w.put(u32(r >> 5), 3)
			} else if sym == 18 {
				w.put(u32(r >> 5), 7)
			}
		}
		d.write_tokens(mut w, false, ns)
	}
	d.w = w
}

fn (mut d Deflater) chunk(src &u8, n int, last bool) {
	cfg := level_config(d.level)
	ns := d.tokenize(src, n, cfg)
	d.write_block(src, n, ns, last)
}

@[direct_array_access]
fn (mut d Deflater) crc32(src []u8) u32 {
	mut crc := u32(0xffffffff)
	tbl := d.crc_table
	n := src.len
	mut i := 0
	for i + 16 <= n {
		c := crc ^ (u32(src[i]) | (u32(src[i + 1]) << 8) | (u32(src[i + 2]) << 16) | (u32(src[i + 3]) << 24))
		crc = tbl[15 * 256 + int(c & 0xff)] ^ tbl[14 * 256 + int((c >> 8) & 0xff)] ^ tbl[13 * 256 + int((c >> 16) & 0xff)] ^ tbl[12 * 256 + int((c >> 24) & 0xff)] ^ tbl[11 * 256 + int(src[i + 4])] ^ tbl[10 * 256 + int(src[i + 5])] ^ tbl[9 * 256 + int(src[i + 6])] ^ tbl[8 * 256 + int(src[i + 7])] ^ tbl[7 * 256 + int(src[i + 8])] ^ tbl[6 * 256 + int(src[i + 9])] ^ tbl[5 * 256 + int(src[i + 10])] ^ tbl[4 * 256 + int(src[i + 11])] ^ tbl[3 * 256 + int(src[i + 12])] ^ tbl[2 * 256 + int(src[i + 13])] ^ tbl[256 + int(src[i + 14])] ^ tbl[int(src[i + 15])]
		i += 16
	}
	for i + 8 <= n {
		c := crc ^ (u32(src[i]) | (u32(src[i + 1]) << 8) | (u32(src[i + 2]) << 16) | (u32(src[i + 3]) << 24))
		crc = tbl[7 * 256 + int(c & 0xff)] ^ tbl[6 * 256 + int((c >> 8) & 0xff)] ^ tbl[5 * 256 + int((c >> 16) & 0xff)] ^ tbl[4 * 256 + int((c >> 24) & 0xff)] ^ tbl[3 * 256 + int(src[i + 4])] ^ tbl[2 * 256 + int(src[i + 5])] ^ tbl[256 + int(src[i + 6])] ^ tbl[int(src[i + 7])]
		i += 8
	}
	for i < n {
		crc = tbl[int((crc ^ u32(src[i])) & 0xff)] ^ (crc >> 8)
		i++
	}
	return crc ^ u32(0xffffffff)
}

fn (mut d Deflater) gzip_into(src []u8, mut out []u8) {
	bound := 10 + src.len + 6 * (src.len / max_chunk + 1) + 8 + 16
	out.clear()
	out.ensure_cap(bound)
	unsafe {
		mut p := &u8(out.data)
		p[0] = 0x1f
		p[1] = 0x8b
		p[2] = 8
		p[3] = 0
		p[4] = 0
		p[5] = 0
		p[6] = 0
		p[7] = 0
		p[8] = if d.level == 9 {
			u8(2)
		} else if d.level == 1 {
			u8(4)
		} else {
			u8(0)
		}
		p[9] = 0xff
		d.w = BitWriter{
			op: p + 10
		}
	}
	if d.level == 0 {
		if src.len == 0 {
			mut w := d.w
			d.write_stored(mut w, unsafe { &u8(src.data) }, 0, true)
			d.w = w
		} else {
			base := unsafe { &u8(src.data) }
			mut start := 0
			for start < src.len {
				end := if start + max_chunk < src.len { start + max_chunk } else { src.len }
				final := end == src.len
				mut w := d.w
				d.write_stored(mut w, unsafe { base + start }, end - start, final)
				d.w = w
				start = end
			}
		}
	} else {
		base := unsafe { &u8(src.data) }
		mut start := 0
		for {
			end := if start + max_chunk < src.len { start + max_chunk } else { src.len }
			final := end == src.len
			d.chunk(unsafe { base + start }, end - start, final)
			start = end
			if final {
				break
			}
		}
	}
	mut w := d.w
	w.flush()
	crc := d.crc32(src)
	total := u32(src.len)
	unsafe {
		mut p := w.op
		p[0] = u8(crc)
		p[1] = u8(crc >> 8)
		p[2] = u8(crc >> 16)
		p[3] = u8(crc >> 24)
		p[4] = u8(total)
		p[5] = u8(total >> 8)
		p[6] = u8(total >> 16)
		p[7] = u8(total >> 24)
		out.len = int(p + 8 - &u8(out.data))
	}
}
