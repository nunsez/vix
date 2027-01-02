module gzip

import compress.gzip as std_gzip

fn le32(bytes []u8, at int) u32 {
	return u32(bytes[at]) | u32(bytes[at + 1]) << 8 | u32(bytes[at + 2]) << 16 | u32(bytes[at + 3]) << 24
}

fn test_deflater_roundtrips_every_level() {
	mut seed := u32(0x12345678)
	mut noise := []u8{len: 1000}
	for i in 0 .. noise.len {
		seed = seed * 1664525 + 1013904223
		noise[i] = u8(seed >> 16)
	}
	mut long := []u8{len: max_chunk + 4096}
	for i in 0 .. long.len {
		seed = seed * 1664525 + 1013904223
		long[i] = u8(seed >> 16)
	}
	bodies := [
		[]u8{},
		'abc'.bytes(),
		'a'.repeat(400).bytes(),
		'{"id":1,"name":"alpha","tags":["sale","popular"]}\n'.repeat(120).bytes(),
		noise,
		long,
	]
	for level in 0 .. 10 {
		mut d := Deflater.new(level)
		mut out := []u8{}
		for i, body in bodies {
			d.gzip_into(body, mut out)
			plain := std_gzip.decompress(out) or {
				panic('level ${level} body ${i}: ${err.msg()}')
			}
			assert plain.len == body.len, 'level ${level} body ${i}: length mismatch'
			assert plain == body, 'level ${level} body ${i}: content mismatch'
		}
	}
}

fn pattern_body(n int) []u8 {
	pattern := '{"id":123,"name":"alpha","tags":["a","b"]}\n'.bytes()
	mut body := []u8{len: n}
	for i in 0 .. n {
		body[i] = pattern[i % pattern.len]
	}
	return body
}

fn test_deflater_roundtrips_chunk_boundaries_and_patterns() {
	unit := '0123456789abcdef'.bytes()
	mut max_distance := []u8{}
	max_distance << unit
	max_distance << 'x'.repeat(window_size - unit.len).bytes()
	max_distance << unit
	bodies := [
		pattern_body(max_chunk - 1),
		pattern_body(max_chunk),
		pattern_body(max_chunk + 1),
		pattern_body(2 * max_chunk),
		pattern_body(2 * max_chunk + 1),
		[u8(0), 255].repeat(600),
		max_distance,
	]
	for level in 0 .. 10 {
		mut d := Deflater.new(level)
		mut out := []u8{}
		for i, body in bodies {
			d.gzip_into(body, mut out)
			plain := std_gzip.decompress(out) or {
				panic('level ${level} body ${i}: ${err.msg()}')
			}
			assert plain.len == body.len, 'level ${level} body ${i}: length mismatch'
			assert plain == body, 'level ${level} body ${i}: content mismatch'
		}
	}
}

fn test_deflater_writes_valid_gzip_header_and_trailer() {
	// CRC-32 (IEEE) of "123456789" is the standard check value.
	body := '123456789'.bytes()
	expected_crc := u32(0xcbf43926)
	for level in 0 .. 10 {
		mut d := Deflater.new(level)
		mut out := []u8{}
		d.gzip_into(body, mut out)
		assert out.len >= 18
		assert out[0] == 0x1f && out[1] == 0x8b, 'level ${level}: bad magic'
		assert out[2] == 8, 'level ${level}: CM must be DEFLATE'
		assert out[3] == 0, 'level ${level}: FLG must be zero'
		for k in 4 .. 8 {
			assert out[k] == 0, 'level ${level}: MTIME byte ${k} must be zero'
		}
		expected_xfl := if level == 9 {
			u8(2)
		} else if level == 1 {
			u8(4)
		} else {
			u8(0)
		}
		assert out[8] == expected_xfl, 'level ${level}: XFL ${out[8]} != ${expected_xfl}'
		assert out[9] == 0xff, 'level ${level}: OS must be unknown'
		assert le32(out, out.len - 8) == expected_crc, 'level ${level}: CRC mismatch'
		assert le32(out, out.len - 4) == u32(body.len), 'level ${level}: ISIZE mismatch'
		plain := std_gzip.decompress(out) or { panic('level ${level}: ${err.msg()}') }
		assert plain == body
	}
}

fn test_deflater_reuses_buffer_and_handles_shrinking_bodies() {
	big := 'abc123'.repeat(2000).bytes()
	bodies := [
		big,
		'x'.bytes(),
		[]u8{},
		'tail'.repeat(100).bytes(),
		pattern_body(max_chunk + 17),
		'z'.bytes(),
	]
	for level in [0, 1, 4, 6, 9] {
		mut d := Deflater.new(level)
		mut out := []u8{}
		out << 'stale bytes'.bytes()
		for i, body in bodies {
			d.gzip_into(body, mut out)
			plain := std_gzip.decompress(out) or {
				panic('level ${level} body ${i}: ${err.msg()}')
			}
			assert plain == body, 'level ${level} body ${i}: content mismatch'
			assert le32(out, out.len - 4) == u32(body.len), 'level ${level} body ${i}: ISIZE mismatch'
		}
	}
}
