module uuidv7

import crypto.rand
import sync.stdatomic
import time

// Generator is a source of time-ordered UUIDs as RFC 9562 defines them: 48 bits
// of Unix milliseconds, a version nibble, a variant and 74 bits that make the id
// unique. The text form is the 36-character 8-4-4-4-12 spelling, so two ids sort
// by the order they were made in, and a database or a log line can use the
// string as its key.
//
// The 74 bits are the monotonic random method of the RFC: they start at a value
// read from the operating system and increment per id, carrying from the 62-bit
// low half into the 12-bit high half, so two ids made in the same millisecond
// differ and stay in order. A generator therefore never repeats an id and never
// goes backwards, for 2^64 ids.
//
// The timestamp never moves backwards either: a wall clock can step back (NTP, a
// restored VM), and the id would stop sorting by the time it was made. The last
// millisecond is kept and reused until the clock passes it.
//
// A generator holds no global state, so it is safe to use from several threads:
// the counter and the timestamp are atomics and the random bits are read once,
// in `new`.
pub struct Generator {
	base u128
mut:
	counter u64
	last_ms u64
}

// new returns a generator seeded from the operating system's random source. It
// is a pointer because the counter is shared by every caller and a copy would
// break the atomicity. The error is the one `crypto.rand` reports when the system
// has no entropy; it is not a programming error, so the caller decides how to
// fail.
pub fn new() !&Generator {
	raw := rand.bytes(10)!
	mut base := u128(0)
	for i in 0 .. 10 {
		base = (base << 8) | u128(raw[i])
	}
	base &= uuid_mask
	// Keep the seed below the range where adding a full 64-bit counter would
	// overflow the 74-bit random field.
	if base >= base_span {
		base -= base_span
	}
	return &Generator{
		base: base
	}
}

// next returns the next id of this generator. The first call uses the seeded
// value plus one, so a fresh generator does not start at the seed itself.
pub fn (g &Generator) next() string {
	n := stdatomic.add_u64(&g.counter, 1)
	// `time.utc()` reads the same wall clock as `time.now()` without the local-time
	// conversion, which costs 270 ns against 40 ns on macOS.
	now := u64(time.utc().unix_milli())
	// `last_ms` only moves forward. A loop rather than a store, because two
	// threads can advance it at once and a later store must not lower it.
	mut prev := stdatomic.load_u64(&g.last_ms)
	for now > prev {
		if stdatomic.compare_and_swap_u64(&g.last_ms, prev, now) {
			break
		}
		prev = stdatomic.load_u64(&g.last_ms)
	}
	ms := if now > prev { now } else { prev }
	v := (g.base + u128(n)) & uuid_mask
	rand_a := u16((v >> 62) & 0xFFF)
	rand_b := u64(v) & ((u64(1) << 62) - 1)
	mut b := [16]u8{}
	b[0] = u8(ms >> 40)
	b[1] = u8(ms >> 32)
	b[2] = u8(ms >> 24)
	b[3] = u8(ms >> 16)
	b[4] = u8(ms >> 8)
	b[5] = u8(ms)
	b[6] = 0x70 | u8(rand_a >> 8)
	b[7] = u8(rand_a)
	b[8] = 0x80 | u8(rand_b >> 56)
	b[9] = u8(rand_b >> 48)
	b[10] = u8(rand_b >> 40)
	b[11] = u8(rand_b >> 32)
	b[12] = u8(rand_b >> 24)
	b[13] = u8(rand_b >> 16)
	b[14] = u8(rand_b >> 8)
	b[15] = u8(rand_b)
	return format(b)
}

const hex_chars = '0123456789abcdef'

// uuid_mask is the 74-bit random field: 12 bits of rand_a and 62 bits of rand_b.
const uuid_mask = (u128(1) << 74) - 1

// base_span is the number of 74-bit seeds that leave room for the whole 64-bit
// counter without wrapping the field.
const base_span = (u128(1) << 74) - (u128(1) << 64)

// format writes the 16 bytes as 8-4-4-4-12 hex. The groups are spelled out
// instead of looped over, so the dashes cost no branch per byte.
fn format(b [16]u8) string {
	mut out := [36]u8{}
	put_pair(mut out, 0, b[0])
	put_pair(mut out, 2, b[1])
	put_pair(mut out, 4, b[2])
	put_pair(mut out, 6, b[3])
	out[8] = `-`
	put_pair(mut out, 9, b[4])
	put_pair(mut out, 11, b[5])
	out[13] = `-`
	put_pair(mut out, 14, b[6])
	put_pair(mut out, 16, b[7])
	out[18] = `-`
	put_pair(mut out, 19, b[8])
	put_pair(mut out, 21, b[9])
	out[23] = `-`
	put_pair(mut out, 24, b[10])
	put_pair(mut out, 26, b[11])
	put_pair(mut out, 28, b[12])
	put_pair(mut out, 30, b[13])
	put_pair(mut out, 32, b[14])
	put_pair(mut out, 34, b[15])
	return out[..].bytestr()
}

// put_pair writes one byte as two hex characters at `at`.
@[direct_array_access; inline]
fn put_pair(mut out [36]u8, at int, v u8) {
	out[at] = hex_chars[v >> 4]
	out[at + 1] = hex_chars[v & 0xF]
}
