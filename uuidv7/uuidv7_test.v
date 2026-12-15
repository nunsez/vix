module uuidv7

import sync.stdatomic
import time

fn test_the_text_form_is_a_36_character_uuid() {
	g := new()!
	id := g.next()
	assert id.len == 36, 'expected 36 characters, got ${id.len}'
	for at in [8, 13, 18, 23] {
		assert id[at] == `-`, 'expected a dash at ${at}, got "${id}"'
	}
	for ch in id {
		if ch == `-` {
			continue
		}
		assert (ch >= `0` && ch <= `9`) || (ch >= `a` && ch <= `f`), 'expected lowercase hex, got "${id}"'
	}
}

@[noinline]
fn clobber_stack() {
	mut buf := [8192]u8{}
	for i in 0 .. buf.len {
		buf[i] = 0xAA
	}
	assert buf[buf.len - 1] == 0xAA
}

@[noinline]
fn formatted_on_stack(raw [16]u8) string {
	return format(raw)
}

fn test_the_formatted_text_survives_the_format_call() {
	mut raw := [16]u8{}
	for i in 0 .. raw.len {
		raw[i] = u8(i)
	}
	id := formatted_on_stack(raw)
	clobber_stack()
	assert id == '00010203-0405-0607-0809-0a0b0c0d0e0f', 'expected the formatted id, got "${id}"'
}

fn test_the_version_and_variant_bits_are_set() {
	g := new()!
	id := g.next()
	assert id[14] == `7`, 'expected version 7, got "${id}"'
	assert id[19] in [`8`, `9`, `a`, `b`], 'expected variant 10, got "${id}"'
}

fn test_ids_from_one_generator_are_unique_and_ordered() {
	g := new()!
	mut ids := []string{cap: 1000}
	for _ in 0 .. 1000 {
		ids << g.next()
	}
	mut seen := map[string]bool{}
	for i, id in ids {
		if seen[id] {
			assert false, 'duplicate id "${id}" at ${i}'
		}
		seen[id] = true
		if i > 0 {
			assert ids[i - 1] < id, 'expected "${ids[i - 1]}" < "${id}"'
		}
	}
	assert seen.len == 1000, 'expected 1000 ids, got ${seen.len}'
}

fn test_the_timestamp_is_the_current_millisecond() {
	g := new()!
	before := time.utc().unix_milli()
	id := g.next()
	after := time.utc().unix_milli()
	ms := timestamp_ms(id)
	assert ms >= before, 'expected a timestamp at or after ${before}, got ${ms}'
	assert ms <= after, 'expected a timestamp at or before ${after}, got ${ms}'
}

fn test_a_backwards_clock_does_not_move_the_timestamp_back() {
	g := new()!
	g.next()
	ahead := u64(time.utc().unix_milli()) + 60_000
	stdatomic.store_u64(&g.last_ms, ahead)
	id := g.next()
	assert timestamp_ms(id) >= i64(ahead), 'expected the held timestamp ${ahead}, got ${timestamp_ms(id)}'
}

fn test_the_seed_leaves_room_for_the_whole_counter() {
	g := new()!
	assert g.base < base_span, 'expected a seed below ${base_span}, got ${g.base}'
}

fn test_two_generators_differ_in_their_random_bits() {
	a := new()!
	b := new()!
	// The random half is everything after the counter: characters 19 to 36.
	assert a.next()[19..36] != b.next()[19..36], 'expected different random bits'
}

fn batch(g &Generator) []string {
	mut out := []string{cap: 500}
	for _ in 0 .. 500 {
		out << g.next()
	}
	return out
}

fn test_one_generator_is_shared_by_threads() {
	g := new()!
	mut threads := []thread []string{}
	for _ in 0 .. 4 {
		threads << spawn batch(g)
	}
	mut seen := map[string]bool{}
	for t in threads {
		for id in t.wait() {
			assert !seen[id], 'duplicate id "${id}" across threads'
			seen[id] = true
		}
	}
	assert seen.len == 2000, 'expected 2000 ids, got ${seen.len}'
}

// timestamp_ms decodes the 48-bit timestamp of a text id.
fn timestamp_ms(id string) i64 {
	mut ms := i64(0)
	for i in 0 .. 13 {
		ch := id[i]
		if ch == `-` {
			continue
		}
		ms = ms * 16 + hex_value(ch)
	}
	return ms
}

fn hex_value(ch u8) i64 {
	if ch >= `0` && ch <= `9` {
		return i64(ch - `0`)
	}
	return i64(ch - `a` + 10)
}
