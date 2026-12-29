module gzip

// max_chunk is the largest number of input bytes a single DEFLATE block carries.
const max_chunk = 65534

// window_size is the maximum LZ77 back-reference distance.
const window_size = 32768

const min_match = 3
const max_match = 258
const hash_size = 8192
const hash_mask = hash_size - 1

const len_base = [u16(3), 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59,
	67, 83, 99, 115, 131, 163, 195, 227, 258]

const len_extra = [u8(0), 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4,
	5, 5, 5, 5, 0]

const dist_base = [u16(1), 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513,
	769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]

const dist_extra = [u8(0), 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
	11, 11, 12, 12, 13, 13]

const cl_order = [u8(16), 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

struct LevelConfig {
	max_chain  int
	nice       int
	max_insert int
}

// Deflater holds the reusable tables of one independent RFC 1951/1952 encoder.
// gzip_into resets the stream state on every call; the tables keep their
// capacity across requests.
struct Deflater {
mut:
	level           int
	bit_buf         u64
	bit_count       int
	crc_table       []u32
	hash_head       []i32
	hash_prev       []i32
	touched         []i32
	touched_count   int
	tok_len         []u16
	tok_dist        []u16
	tok_count       int
	lit_freq        []u32
	dist_freq       []u32
	bl_freq         []u32
	lit_len         []u8
	dist_len        []u8
	bl_len          []u8
	lit_code        []u16
	dist_code       []u16
	bl_code         []u16
	fixed_lit_code  []u16
	fixed_lit_len   []u8
	fixed_dist_code []u16
	bl_count        []i32
	next_code       []u32
	order           []u16
	tmp_order       []u16
	fcount          []u32
	radix_count     []u32
	raw_len         []u16
	node_left       []i32
	node_right      []i32
	node_weight     []u32
	dfs_node        []i32
	dfs_depth       []u16
	all_lens        []u8
	rle_sym         []u8
	rle_extra       []u8
	dyn_lit_count   int
	dyn_dist_count  int
	dyn_hclen       int
	dyn_rle_count   int
	len_sym         []u8
	dist_sym        []u8
}

fn Deflater.new(level int) &Deflater {
	mut d := &Deflater{
		level:           level
		crc_table:       []u32{len: 4096}
		hash_head:       []i32{len: hash_size, init: i32(-1)}
		hash_prev:       []i32{len: max_chunk}
		touched:         []i32{len: hash_size}
		tok_len:         []u16{len: max_chunk}
		tok_dist:        []u16{len: max_chunk}
		lit_freq:        []u32{len: 286}
		dist_freq:       []u32{len: 30}
		bl_freq:         []u32{len: 19}
		lit_len:         []u8{len: 286}
		dist_len:        []u8{len: 30}
		bl_len:          []u8{len: 19}
		lit_code:        []u16{len: 286}
		dist_code:       []u16{len: 30}
		bl_code:         []u16{len: 19}
		fixed_lit_code:  []u16{len: 288}
		fixed_lit_len:   []u8{len: 288}
		fixed_dist_code: []u16{len: 32}
		bl_count:        []i32{len: 32}
		next_code:       []u32{len: 32}
		order:           []u16{len: 286}
		tmp_order:       []u16{len: 286}
		fcount:          []u32{len: 1025}
		radix_count:     []u32{len: 256}
		raw_len:         []u16{len: 286}
		node_left:       []i32{len: 572}
		node_right:      []i32{len: 572}
		node_weight:     []u32{len: 572}
		dfs_node:        []i32{len: 572}
		dfs_depth:       []u16{len: 572}
		all_lens:        []u8{len: 316}
		rle_sym:         []u8{len: 316}
		rle_extra:       []u8{len: 316}
		len_sym:         []u8{len: 259}
		dist_sym:        []u8{len: 32769}
	}
	d.init_crc_table()
	d.init_symbol_tables()
	d.init_fixed_tables()
	return d
}

fn (mut d Deflater) init_crc_table() {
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

fn (mut d Deflater) init_symbol_tables() {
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
}

fn (mut d Deflater) init_fixed_tables() {
	for sym in 0 .. 288 {
		if sym <= 143 {
			d.fixed_lit_len[sym] = 8
		} else if sym <= 255 {
			d.fixed_lit_len[sym] = 9
		} else if sym <= 279 {
			d.fixed_lit_len[sym] = 7
		} else {
			d.fixed_lit_len[sym] = 8
		}
	}
	d.assign_codes(d.fixed_lit_len, mut d.fixed_lit_code, 288, 15)
	for sym in 0 .. 32 {
		d.fixed_dist_code[sym] = reverse_bits(u32(sym), 5)
	}
}

fn level_config(level int) LevelConfig {
	if level == 1 {
		return LevelConfig{
			max_chain:  4
			nice:       8
			max_insert: 0
		}
	}
	if level == 2 {
		return LevelConfig{
			max_chain:  4
			nice:       16
			max_insert: 2
		}
	}
	if level == 3 {
		return LevelConfig{
			max_chain:  6
			nice:       16
			max_insert: 3
		}
	}
	if level == 4 {
		return LevelConfig{
			max_chain:  6
			nice:       24
			max_insert: 4
		}
	}
	if level == 5 {
		return LevelConfig{
			max_chain:  8
			nice:       32
			max_insert: 6
		}
	}
	if level == 6 {
		return LevelConfig{
			max_chain:  12
			nice:       48
			max_insert: 8
		}
	}
	if level == 7 {
		return LevelConfig{
			max_chain:  24
			nice:       64
			max_insert: 16
		}
	}
	if level == 8 {
		return LevelConfig{
			max_chain:  32
			nice:       128
			max_insert: 32
		}
	}
	return LevelConfig{
		max_chain:  128
		nice:       258
		max_insert: 64
	}
}

@[inline]
fn (mut d Deflater) write_bits(mut out []u8, value u32, count int) {
	if count == 0 {
		return
	}
	d.bit_buf |= u64(value) << u64(d.bit_count)
	d.bit_count += count
	for d.bit_count >= 8 {
		out << u8(d.bit_buf & 0xff)
		d.bit_buf >>= 8
		d.bit_count -= 8
	}
}

@[inline]
fn (mut d Deflater) flush_align(mut out []u8) {
	if d.bit_count > 0 {
		out << u8(d.bit_buf & 0xff)
		d.bit_buf = 0
		d.bit_count = 0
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

@[direct_array_access]
fn (mut d Deflater) assign_codes(lengths []u8, mut codes []u16, alphabet int, max_bits int) {
	for i in 0 .. max_bits + 1 {
		d.bl_count[i] = 0
	}
	for sym in 0 .. alphabet {
		l := int(lengths[sym])
		if l > 0 {
			d.bl_count[l]++
		}
	}
	mut code := u32(0)
	d.next_code[0] = 0
	for bits in 1 .. max_bits + 1 {
		code = (code + u32(d.bl_count[bits - 1])) << 1
		d.next_code[bits] = code
	}
	for sym in 0 .. alphabet {
		l := int(lengths[sym])
		if l > 0 {
			c := d.next_code[l]
			d.next_code[l] = c + 1
			codes[sym] = reverse_bits(c, l)
		} else {
			codes[sym] = 0
		}
	}
}

@[direct_array_access; inline]
fn hash3(src []u8, p int) int {
	v := (u32(src[p]) << 16) | (u32(src[p + 1]) << 8) | u32(src[p + 2])
	return int(((v * u32(2654435761)) >> 19) & hash_mask)
}

@[inline]
fn load_u64(p &u8) u64 {
	return unsafe { *&u64(p) }
}

@[direct_array_access]
fn (mut d Deflater) tokenize(src []u8, start int, end int, cfg LevelConfig) int {
	n := end - start
	for i in 0 .. d.touched_count {
		d.hash_head[d.touched[i]] = -1
	}
	d.touched_count = 0
	d.tok_count = 0
	for i in 0 .. 286 {
		d.lit_freq[i] = 0
	}
	for i in 0 .. 30 {
		d.dist_freq[i] = 0
	}
	mut extra_total := 0
	mut pos := 0
	for pos < n {
		mut best_len := 0
		mut best_dist := 0
		if pos + 2 < n {
			h := hash3(src, start + pos)
			prev_pos := int(d.hash_head[h])
			if prev_pos < 0 {
				d.touched[d.touched_count] = h
				d.touched_count++
			}
			d.hash_prev[pos] = i32(prev_pos)
			d.hash_head[h] = i32(pos)
			if prev_pos >= 0 {
				max_len := if n - pos < max_match { n - pos } else { max_match }
				mut cur := prev_pos
				mut depth := 0
				for cur >= 0 && depth < cfg.max_chain && pos - cur <= window_size {
					if best_len >= max_len {
						break
					}
					if src[start + cur] == src[start + pos]
						&& src[start + cur + best_len] == src[start + pos + best_len] {
						mut ml := 0
						for ml + 8 <= max_len {
							a := unsafe { load_u64(&u8(src.data) + start + cur + ml) }
							b := unsafe { load_u64(&u8(src.data) + start + pos + ml) }
							if a != b {
								break
							}
							ml += 8
						}
						for ml < max_len
							&& src[start + cur + ml] == src[start + pos + ml] {
							ml++
						}
						if ml > best_len {
							best_len = ml
							best_dist = pos - cur
							if best_len >= cfg.nice {
								break
							}
						}
					}
					cur = int(d.hash_prev[cur])
					depth++
				}
			}
		}
		if best_len >= min_match {
			d.tok_len[d.tok_count] = u16(best_len)
			d.tok_dist[d.tok_count] = u16(best_dist)
			d.tok_count++
			lc := int(d.len_sym[best_len])
			d.lit_freq[257 + lc]++
			extra_total += int(len_extra[lc])
			dc := int(d.dist_sym[best_dist])
			d.dist_freq[dc]++
			extra_total += int(dist_extra[dc])
			if cfg.max_insert > 0 && best_len <= cfg.max_insert {
				for k in 1 .. best_len {
					ip := pos + k
					if ip + 2 < n {
						ih := hash3(src, start + ip)
						old_head := d.hash_head[ih]
						if old_head < 0 {
							d.touched[d.touched_count] = ih
							d.touched_count++
						}
						d.hash_prev[ip] = old_head
						d.hash_head[ih] = i32(ip)
					}
				}
			}
			pos += best_len
		} else {
			b := src[start + pos]
			d.tok_len[d.tok_count] = u16(b)
			d.tok_dist[d.tok_count] = 0
			d.tok_count++
			d.lit_freq[int(b)]++
			pos++
		}
	}
	d.lit_freq[256]++
	return extra_total
}

@[direct_array_access]
fn (mut d Deflater) build_huffman(freqs []u32, mut lengths []u8, alphabet int, max_bits int) {
	for i in 0 .. alphabet {
		lengths[i] = 0
	}
	mut k := 0
	mut max_freq := u32(0)
	for sym in 0 .. alphabet {
		f := freqs[sym]
		if f > 0 {
			d.order[k] = u16(sym)
			if f > max_freq {
				max_freq = f
			}
			k++
		}
	}
	if k == 0 {
		lengths[0] = 1
		return
	}
	if k == 1 {
		lengths[int(d.order[0])] = 1
		return
	}
	if max_freq <= 1024 {
		limit := int(max_freq) + 1
		for i in 0 .. limit {
			d.fcount[i] = 0
		}
		for i in 0 .. k {
			d.fcount[int(freqs[int(d.order[i])])]++
		}
		mut sum := u32(0)
		for f in 0 .. limit {
			c := d.fcount[f]
			d.fcount[f] = sum
			sum += c
		}
		for i in 0 .. k {
			sym := int(d.order[i])
			f := int(freqs[sym])
			pos := int(d.fcount[f])
			d.tmp_order[pos] = u16(sym)
			d.fcount[f]++
		}
		for i in 0 .. k {
			d.order[i] = d.tmp_order[i]
		}
	} else {
		for i in 0 .. 256 {
			d.radix_count[i] = 0
		}
		for i in 0 .. k {
			sym := int(d.order[i])
			d.radix_count[int(freqs[sym] & 0xff)]++
		}
		mut sum := u32(0)
		for i in 0 .. 256 {
			c := d.radix_count[i]
			d.radix_count[i] = sum
			sum += c
		}
		for i in 0 .. k {
			sym := int(d.order[i])
			b := int(freqs[sym] & 0xff)
			pos := int(d.radix_count[b])
			d.tmp_order[pos] = u16(sym)
			d.radix_count[b]++
		}
		for i in 0 .. 256 {
			d.radix_count[i] = 0
		}
		for i in 0 .. k {
			sym := int(d.tmp_order[i])
			d.radix_count[int((freqs[sym] >> 8) & 0xff)]++
		}
		sum = 0
		for i in 0 .. 256 {
			c := d.radix_count[i]
			d.radix_count[i] = sum
			sum += c
		}
		for i in 0 .. k {
			sym := int(d.tmp_order[i])
			b := int((freqs[sym] >> 8) & 0xff)
			pos := int(d.radix_count[b])
			d.order[pos] = u16(sym)
			d.radix_count[b]++
		}
	}
	mut leaf_i := 0
	mut internal_i := k
	mut next_node := k
	for _ in 0 .. k - 1 {
		mut a := 0
		if leaf_i < k
			&& (internal_i >= next_node || freqs[int(d.order[leaf_i])] <= d.node_weight[internal_i]) {
			a = leaf_i
			leaf_i++
		} else {
			a = internal_i
			internal_i++
		}
		mut b := 0
		if leaf_i < k
			&& (internal_i >= next_node || freqs[int(d.order[leaf_i])] <= d.node_weight[internal_i]) {
			b = leaf_i
			leaf_i++
		} else {
			b = internal_i
			internal_i++
		}
		wa := if a < k { freqs[int(d.order[a])] } else { d.node_weight[a] }
		wb := if b < k { freqs[int(d.order[b])] } else { d.node_weight[b] }
		d.node_weight[next_node] = wa + wb
		d.node_left[next_node] = i32(a)
		d.node_right[next_node] = i32(b)
		next_node++
	}
	root := next_node - 1
	mut sp := 0
	d.dfs_node[sp] = i32(root)
	d.dfs_depth[sp] = 0
	sp++
	mut max_depth := 0
	for sp > 0 {
		sp--
		node := int(d.dfs_node[sp])
		depth := int(d.dfs_depth[sp])
		if node < k {
			d.raw_len[node] = u16(depth)
			if depth > max_depth {
				max_depth = depth
			}
		} else {
			l := int(d.node_left[node])
			r := int(d.node_right[node])
			d.dfs_node[sp] = i32(l)
			d.dfs_depth[sp] = u16(depth + 1)
			sp++
			d.dfs_node[sp] = i32(r)
			d.dfs_depth[sp] = u16(depth + 1)
			sp++
		}
	}
	if max_depth <= max_bits {
		for i in 0 .. k {
			lengths[int(d.order[i])] = u8(d.raw_len[i])
		}
		return
	}
	for bits in 0 .. max_bits + 1 {
		d.bl_count[bits] = 0
	}
	mut overflow := 0
	for i in 0 .. k {
		mut l := int(d.raw_len[i])
		if l > max_bits {
			l = max_bits
			overflow++
		}
		d.bl_count[l]++
	}
	for overflow > 0 {
		mut bits := max_bits - 1
		for bits > 0 && d.bl_count[bits] == 0 {
			bits--
		}
		d.bl_count[bits]--
		d.bl_count[bits + 1] += 2
		d.bl_count[max_bits]--
		overflow -= 2
	}
	mut si := 0
	for bits := max_bits; bits >= 1; bits-- {
		cnt := int(d.bl_count[bits])
		for _ in 0 .. cnt {
			sym := int(d.order[si])
			lengths[sym] = u8(bits)
			si++
		}
	}
}

@[direct_array_access]
fn (mut d Deflater) prepare_dynamic(extra_total int) int {
	mut lit_count := 286
	for lit_count > 257 && d.lit_len[lit_count - 1] == 0 {
		lit_count--
	}
	mut dist_count := 30
	for dist_count > 1 && d.dist_len[dist_count - 1] == 0 {
		dist_count--
	}
	total := lit_count + dist_count
	for i in 0 .. lit_count {
		d.all_lens[i] = d.lit_len[i]
	}
	for i in 0 .. dist_count {
		d.all_lens[lit_count + i] = d.dist_len[i]
	}
	for i in 0 .. 19 {
		d.bl_freq[i] = 0
	}
	mut rle_count := 0
	mut i := 0
	for i < total {
		val := d.all_lens[i]
		mut run := 1
		for i + run < total && d.all_lens[i + run] == val {
			run++
		}
		if val == 0 {
			mut r := run
			for r >= 11 {
				cnt := if r > 138 { 138 } else { r }
				d.rle_sym[rle_count] = 18
				d.rle_extra[rle_count] = u8(cnt - 11)
				d.bl_freq[18]++
				rle_count++
				r -= cnt
			}
			for r >= 3 {
				cnt := if r > 10 { 10 } else { r }
				d.rle_sym[rle_count] = 17
				d.rle_extra[rle_count] = u8(cnt - 3)
				d.bl_freq[17]++
				rle_count++
				r -= cnt
			}
			for r > 0 {
				d.rle_sym[rle_count] = 0
				d.rle_extra[rle_count] = 0
				d.bl_freq[0]++
				rle_count++
				r--
			}
		} else {
			d.rle_sym[rle_count] = val
			d.rle_extra[rle_count] = 0
			d.bl_freq[val]++
			rle_count++
			mut r := run - 1
			for r >= 3 {
				cnt := if r > 6 { 6 } else { r }
				d.rle_sym[rle_count] = 16
				d.rle_extra[rle_count] = u8(cnt - 3)
				d.bl_freq[16]++
				rle_count++
				r -= cnt
			}
			for r > 0 {
				d.rle_sym[rle_count] = val
				d.rle_extra[rle_count] = 0
				d.bl_freq[val]++
				rle_count++
				r--
			}
		}
		i += run
	}
	d.build_huffman(d.bl_freq, mut d.bl_len, 19, 7)
	mut hclen_count := 19
	for hclen_count > 4 && d.bl_len[int(cl_order[hclen_count - 1])] == 0 {
		hclen_count--
	}
	mut cost := 3 + 5 + 5 + 4 + 3 * hclen_count
	for k in 0 .. rle_count {
		sym := int(d.rle_sym[k])
		cost += int(d.bl_len[sym])
		if sym == 16 {
			cost += 2
		} else if sym == 17 {
			cost += 3
		} else if sym == 18 {
			cost += 7
		}
	}
	for sym in 0 .. 286 {
		f := d.lit_freq[sym]
		if f > 0 {
			cost += int(f) * int(d.lit_len[sym])
		}
	}
	for sym in 0 .. 30 {
		f := d.dist_freq[sym]
		if f > 0 {
			cost += int(f) * int(d.dist_len[sym])
		}
	}
	cost += extra_total
	d.dyn_lit_count = lit_count
	d.dyn_dist_count = dist_count
	d.dyn_hclen = hclen_count
	d.dyn_rle_count = rle_count
	return cost
}

@[direct_array_access]
fn (mut d Deflater) write_tokens(mut out []u8, fixed bool) {
	for i in 0 .. d.tok_count {
		dist := int(d.tok_dist[i])
		val := int(d.tok_len[i])
		if dist == 0 {
			if fixed {
				d.write_bits(mut out, u32(d.fixed_lit_code[val]), int(d.fixed_lit_len[val]))
			} else {
				d.write_bits(mut out, u32(d.lit_code[val]), int(d.lit_len[val]))
			}
		} else {
			lc := int(d.len_sym[val])
			sym := 257 + lc
			if fixed {
				d.write_bits(mut out, u32(d.fixed_lit_code[sym]), int(d.fixed_lit_len[sym]))
			} else {
				d.write_bits(mut out, u32(d.lit_code[sym]), int(d.lit_len[sym]))
			}
			eb := int(len_extra[lc])
			if eb > 0 {
				d.write_bits(mut out, u32(val - int(len_base[lc])), eb)
			}
			dc := int(d.dist_sym[dist])
			if fixed {
				d.write_bits(mut out, u32(d.fixed_dist_code[dc]), 5)
			} else {
				d.write_bits(mut out, u32(d.dist_code[dc]), int(d.dist_len[dc]))
			}
			deb := int(dist_extra[dc])
			if deb > 0 {
				d.write_bits(mut out, u32(dist - int(dist_base[dc])), deb)
			}
		}
	}
	if fixed {
		d.write_bits(mut out, u32(d.fixed_lit_code[256]), int(d.fixed_lit_len[256]))
	} else {
		d.write_bits(mut out, u32(d.lit_code[256]), int(d.lit_len[256]))
	}
}

fn (mut d Deflater) write_compressed_block(mut out []u8, src []u8, start int, end int, final bool, cfg LevelConfig) {
	n := end - start
	extra_total := d.tokenize(src, start, end, cfg)
	d.build_huffman(d.lit_freq, mut d.lit_len, 286, 15)
	d.build_huffman(d.dist_freq, mut d.dist_len, 30, 15)
	dyn_cost := d.prepare_dynamic(extra_total)
	mut fixed_cost := 3 + extra_total
	for sym in 0 .. 286 {
		f := int(d.lit_freq[sym])
		if f > 0 {
			fixed_cost += f * int(d.fixed_lit_len[sym])
		}
	}
	for sym in 0 .. 30 {
		f := int(d.dist_freq[sym])
		if f > 0 {
			fixed_cost += f * 5
		}
	}
	pad := (8 - ((d.bit_count + 3) % 8)) % 8
	stored_cost := 3 + pad + 32 + n * 8
	mut btype := 0
	mut best := stored_cost
	if fixed_cost < best {
		best = fixed_cost
		btype = 1
	}
	if dyn_cost < best {
		btype = 2
	}
	d.write_bits(mut out, if final { u32(1) } else { u32(0) }, 1)
	d.write_bits(mut out, u32(btype), 2)
	if btype == 0 {
		d.flush_align(mut out)
		out << u8(n & 0xff)
		out << u8((n >> 8) & 0xff)
		nl := n ^ 0xffff
		out << u8(nl & 0xff)
		out << u8((nl >> 8) & 0xff)
		if n > 0 {
			out << src[start..end]
		}
		return
	}
	if btype == 1 {
		d.write_tokens(mut out, true)
		return
	}
	d.assign_codes(d.lit_len, mut d.lit_code, 286, 15)
	d.assign_codes(d.dist_len, mut d.dist_code, 30, 15)
	d.assign_codes(d.bl_len, mut d.bl_code, 19, 7)
	d.write_bits(mut out, u32(d.dyn_lit_count - 257), 5)
	d.write_bits(mut out, u32(d.dyn_dist_count - 1), 5)
	d.write_bits(mut out, u32(d.dyn_hclen - 4), 4)
	for i in 0 .. d.dyn_hclen {
		d.write_bits(mut out, u32(d.bl_len[int(cl_order[i])]), 3)
	}
	for i in 0 .. d.dyn_rle_count {
		sym := int(d.rle_sym[i])
		d.write_bits(mut out, u32(d.bl_code[sym]), int(d.bl_len[sym]))
		if sym == 16 {
			d.write_bits(mut out, u32(d.rle_extra[i]), 2)
		} else if sym == 17 {
			d.write_bits(mut out, u32(d.rle_extra[i]), 3)
		} else if sym == 18 {
			d.write_bits(mut out, u32(d.rle_extra[i]), 7)
		}
	}
	d.write_tokens(mut out, false)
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
	out.clear()
	d.bit_buf = 0
	d.bit_count = 0
	out << u8(0x1f)
	out << u8(0x8b)
	out << u8(8)
	out << u8(0)
	out << u8(0)
	out << u8(0)
	out << u8(0)
	out << u8(0)
	xfl := if d.level == 9 {
		u8(2)
	} else if d.level == 1 {
		u8(4)
	} else {
		u8(0)
	}
	out << xfl
	out << u8(0xff)
	if d.level == 0 {
		if src.len == 0 {
			d.write_bits(mut out, u32(1), 1)
			d.write_bits(mut out, u32(0), 2)
			d.flush_align(mut out)
			out << u8(0)
			out << u8(0)
			out << u8(0xff)
			out << u8(0xff)
		} else {
			mut start := 0
			for start < src.len {
				end := if start + max_chunk < src.len { start + max_chunk } else { src.len }
				final := end == src.len
				d.write_bits(mut out, if final { u32(1) } else { u32(0) }, 1)
				d.write_bits(mut out, u32(0), 2)
				d.flush_align(mut out)
				n := end - start
				out << u8(n & 0xff)
				out << u8((n >> 8) & 0xff)
				nl := n ^ 0xffff
				out << u8(nl & 0xff)
				out << u8((nl >> 8) & 0xff)
				out << src[start..end]
				start = end
			}
		}
	} else {
		cfg := level_config(d.level)
		if src.len == 0 {
			d.write_compressed_block(mut out, src, 0, 0, true, cfg)
		} else {
			mut start := 0
			for start < src.len {
				end := if start + max_chunk < src.len { start + max_chunk } else { src.len }
				final := end == src.len
				d.write_compressed_block(mut out, src, start, end, final, cfg)
				start = end
			}
		}
	}
	d.flush_align(mut out)
	crc := d.crc32(src)
	out << u8(crc & 0xff)
	out << u8((crc >> 8) & 0xff)
	out << u8((crc >> 16) & 0xff)
	out << u8((crc >> 24) & 0xff)
	total_size := u32(src.len)
	out << u8(total_size & 0xff)
	out << u8((total_size >> 8) & 0xff)
	out << u8((total_size >> 16) & 0xff)
	out << u8((total_size >> 24) & 0xff)
}
