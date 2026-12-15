module vix

import time

// LimitState is the app struct of these tests: a handler increments it, so a
// request that never reached the chain is visible as an unchanged counter.
@[heap]
struct LimitState {
mut:
	hits int
}

fn (mut s LimitState) hit() {
	s.hits++
}

// limit_app builds an app with a cheap route, a slow route and a route that
// reports whether the request still has budget.
fn limit_app(state &LimitState, limits Limits) !&App {
	app := new(state)
	app.configure(limits: limits)
	app.routes(fn (mut r Router) ! {
		r.get('/hit', fn (mut c Ctx) ! {
			c.app[LimitState]().hit()
			c.resp.text('ok')
		})!
		r.get('/slow', fn (mut c Ctx) ! {
			c.app[LimitState]().hit()
			time.sleep(50 * time.millisecond)
			c.resp.text('slow')
		})!
		r.get('/budget', fn (mut c Ctx) ! {
			c.resp.text('${c.req.remaining() > 0}')
		})!
	})!
	return app
}

// limit_request builds the adapter-side request a test serves.
fn limit_request(path string, headers string, body string) &RawRequest {
	return &RawRequest{
		method:  'GET'.bytes()
		path:    path.bytes()
		headers: headers.bytes()
		source:  BodySource(Buffered{
			data: body.bytes()
		})
	}
}

// limit_text returns the text of a text body, or `''` for any other variant.
fn limit_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn test_every_unset_limit_resolves_to_its_default() {
	got := Limits{}.resolved()
	assert got.max_body_size == default_max_body_size, 'expected the default ${default_max_body_size}, got ${got.max_body_size}'
	assert got.max_header_count == default_max_header_count, 'expected the default ${default_max_header_count}, got ${got.max_header_count}'
	assert got.max_header_size == default_max_header_size, 'expected the default ${default_max_header_size}, got ${got.max_header_size}'
	assert got.request_timeout == 0, 'expected no deadline by default, got ${got.request_timeout}'
	assert got.max_concurrent == default_max_concurrent, 'expected the default ${default_max_concurrent}, got ${got.max_concurrent}'
}

fn test_setting_one_limit_keeps_the_others() {
	got := Limits{
		max_body_size: 10
	}.resolved()
	assert got.max_body_size == 10, 'expected the configured 10, got ${got.max_body_size}'
	assert got.max_header_count == default_max_header_count, 'expected the default ${default_max_header_count}, got ${got.max_header_count}'
}

fn test_merged_accumulates_instead_of_resetting() {
	first := Limits{
		max_body_size: 10
	}
	second := Limits{
		max_header_count: 5
	}
	got := first.merged(second).resolved()
	assert got.max_body_size == 10, 'expected the configured 10, got ${got.max_body_size}'
	assert got.max_header_count == 5, 'expected the merged 5, got ${got.max_header_count}'
	assert got.max_header_size == default_max_header_size, 'expected the default ${default_max_header_size}, got ${got.max_header_size}'
}

fn test_an_oversized_body_is_a_413() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_body_size: 8
	})!
	r := app.serve(limit_request('/hit', '', 'more than eight bytes'))
	assert r.status == 413, 'expected 413, got ${r.status}'
	assert state.hits == 0, 'the chain must not run for a rejected body'
	assert limit_text(r).contains('payload_too_large'), 'expected the code payload_too_large, got ${limit_text(r)}'
}

fn test_a_body_at_the_limit_passes() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_body_size: 8
	})!
	r := app.serve(limit_request('/hit', '', '12345678'))
	assert r.status == 200, 'expected 200, got ${r.status}'
	assert state.hits == 1
}

fn test_an_oversized_body_is_a_413_before_a_miss() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_body_size: 8
	})!
	r := app.serve(limit_request('/missing', '', 'more than eight bytes'))
	assert r.status == 413, 'expected 413 before a 404, got ${r.status}'
	assert state.hits == 0
}

fn test_an_oversized_header_block_is_a_431() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_header_size: 16
	})!
	r := app.serve(limit_request('/hit', 'X-A: 0123456789abcdef\r\n', ''))
	assert r.status == 431, 'expected 431, got ${r.status}'
	assert state.hits == 0, 'the chain must not run for a rejected header block'
	assert limit_text(r).contains('headers_too_large'), 'expected the code headers_too_large, got ${limit_text(r)}'
}

fn test_too_many_headers_is_a_431() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_header_count: 2
	})!
	r := app.serve(limit_request('/hit', 'X-A: 1\r\nX-B: 2\r\nX-C: 3\r\n', ''))
	assert r.status == 431, 'expected 431, got ${r.status}'
	assert state.hits == 0, 'the chain must not run for a rejected header block'
}

fn test_the_adapter_supplied_header_count_is_used() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_header_count: 2
	})!
	mut raw := limit_request('/hit', '', '')
	// No block at all, so only the supplied count can trip the limit: this proves
	// the dispatcher reads the field instead of recounting.
	raw.header_count = 3
	r := app.serve(raw)
	assert r.status == 431, 'expected 431, got ${r.status}'
	assert state.hits == 0
}

fn test_a_request_over_its_deadline_is_a_504() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		request_timeout: 10 * time.millisecond
	})!
	r := app.serve(limit_request('/slow', '', ''))
	assert r.status == 504, 'expected 504, got ${r.status}'
	assert state.hits == 1, 'the handler ran, its response was replaced by the timeout'
	assert limit_text(r).contains('request_timeout'), 'expected the code request_timeout, got ${limit_text(r)}'
}

fn test_a_request_inside_its_deadline_keeps_its_response() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		request_timeout: 30 * time.second
	})!
	r := app.serve(limit_request('/hit', '', ''))
	assert r.status == 200, 'expected 200, got ${r.status}'
	assert state.hits == 1
}

fn test_a_handler_sees_the_remaining_budget() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		request_timeout: 30 * time.second
	})!
	r := app.serve(limit_request('/budget', '', ''))
	assert limit_text(r) == 'true', 'expected a positive budget, got ${limit_text(r)}'
}

fn test_a_full_server_is_a_503() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_concurrent: 1
	})!
	assert app.acquire(1), 'the first slot must be free'
	r := app.serve(limit_request('/hit', '', ''))
	assert r.status == 503, 'expected 503, got ${r.status}'
	assert state.hits == 0, 'the chain must not run without a slot'
	assert limit_text(r).contains('too_many_requests'), 'expected the code too_many_requests, got ${limit_text(r)}'
	app.release()
	r2 := app.serve(limit_request('/hit', '', ''))
	assert r2.status == 200, 'expected 200 after the release, got ${r2.status}'
	assert state.hits == 1
}

fn test_a_slot_is_returned_after_every_response() {
	state := &LimitState{}
	app := limit_app(state, Limits{})!
	app.serve(limit_request('/hit', '', ''))
	assert app.inflight == 0, 'a served request must return its slot'
	app.serve(limit_request('/missing', '', ''))
	assert app.inflight == 0, 'a miss must return its slot too'
	assert state.hits == 1
}

fn test_every_response_expires_the_context() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_body_size: 8
	})!
	mut served := Ctx{}
	app.serve_into(mut served, limit_request('/hit', '', ''))
	assert served.req.expired, 'a served context must be marked expired'
	mut rejected := Ctx{}
	app.serve_into(mut rejected, limit_request('/hit', '', 'more than eight bytes'))
	assert rejected.req.expired, 'a rejected context must be marked expired'
	mut missing := Ctx{}
	app.serve_into(mut missing, limit_request('/missing', '', ''))
	assert missing.req.expired, 'a miss must be marked expired'
}

fn test_reset_clears_the_deadline() {
	mut c := Ctx{
		req: Request{
			deadline: 1
		}
	}
	assert c.req.timed_out(), 'a deadline in the past must read as timed out'
	assert c.req.remaining() == 0
	c.reset()
	assert c.req.deadline == 0, 'expected 0, got ${c.req.deadline}'
	assert !c.req.timed_out()
	assert c.req.remaining() == 0
}

fn test_the_header_count_stops_at_the_limit() {
	block := 'X-A: 1\r\n'.repeat(1000).bytes()
	assert header_count_upto(block, 2) == 3, 'expected the scan to stop at 3'
	assert header_count_upto(block, 1000) == 1000, 'a limit the block meets is counted in full'
	assert header_count_upto('X-A: 1'.bytes(), 2) == 1, 'a block with no trailing newline still counts'
}

// header_count_reference is the plain byte loop `header_count_upto` must agree
// with. It is written out here rather than called from the implementation, so a
// change to the scan is checked against a shape that is obvious by inspection.
fn header_count_reference(raw []u8, limit int) int {
	mut count := 0
	for i in 0 .. raw.len {
		if raw[i] == `\n` {
			count++
			if count > limit {
				return count
			}
		}
	}
	if raw.len > 0 && raw[raw.len - 1] != `\n` {
		count++
	}
	return count
}

// assert_header_count compares the scan with the reference on both questions the
// caller asks: the exact count under the limit and the "over the limit" verdict.
// The count above the limit is `limit + 1` by contract, so it is not compared.
fn assert_header_count(raw []u8, limit int) {
	want := header_count_reference(raw, limit)
	got := header_count_upto(raw, limit)
	assert got > limit || got == want, 'block of ${raw.len} B, limit ${limit}: expected ${want}, got ${got}'
	assert (got > limit) == (want > limit), 'block of ${raw.len} B, limit ${limit}: the verdict differs'
}

fn test_the_header_count_agrees_with_the_byte_loop() {
	// Every length around the eight-byte word boundary, so the tail and the word
	// path are both exercised on a block whose last line does and does not end
	// with a newline.
	for lines in 0 .. 12 {
		block := 'X-A: 1\r\n'.repeat(lines).bytes()
		for limit in [1, 2, 3, 100] {
			assert_header_count(block, limit)
		}
		// the same block with the final newline removed
		if block.len > 0 {
			assert_header_count(block[..block.len - 1], 1)
			assert_header_count(block[..block.len - 1], 2)
			assert_header_count(block[..block.len - 1], 100)
		}
	}
	assert_header_count([]u8{}, 1)
	assert_header_count('\n'.bytes(), 1)
	assert_header_count('\r\n'.bytes(), 1)
}

fn test_the_header_count_does_not_count_0x8a_as_a_newline() {
	for raw in ['X: \xd0\x8a\r\nY: 1\r\n'.bytes(), 'X: \x8a\r\nY: 1\r\n'.bytes()] {
		assert_header_count(raw, 100)
		assert header_count_upto(raw, 100) == 2, 'expected 2 headers, got ${header_count_upto(raw, 100)}'
	}
}

fn test_a_vertical_tab_after_a_newline_is_one_header() {
	// The mask the classic zero-byte trick uses has a borrow that crosses a byte
	// boundary: a `0x0b` right after a `\n` in the same word gets a marker of its
	// own and counts twice. This pins the exact mask at every position in a word.
	for at in 0 .. 16 {
		mut block := []u8{len: 24, init: `a`}
		block[at] = `\n`
		block[at + 1] = 0x0b
		for limit in [1, 2, 100] {
			assert_header_count(block, limit)
		}
	}
	// A run of them, which is the shape that propagates in the inexact mask.
	block := '\n\x0b'.repeat(20).bytes()
	assert_header_count(block, 5)
	assert_header_count(block, 100)
}

fn test_the_header_count_survives_adversarial_bytes() {
	// A deterministic fuzz over the bytes that matter to the mask. The coverage
	// count is asserted, so the test cannot quietly stop generating the pattern
	// that broke the first version of the scan.
	mut seed := u64(0x2545F4914F6CDD1D)
	mut adversarial := 0
	for _ in 0 .. 20_000 {
		seed ^= seed << 13
		seed ^= seed >> 7
		seed ^= seed << 17
		length := int(seed % 64)
		mut block := []u8{len: length}
		for i in 0 .. length {
			seed ^= seed << 13
			seed ^= seed >> 7
			seed ^= seed << 17
			block[i] = match int(seed % 6) {
				0 { u8(`\n`) }
				1 { u8(0x0b) }
				2 { u8(0x00) }
				3 { u8(0x01) }
				4 { u8(0xff) }
				else { u8(seed % 256) }
			}
		}
		for i in 0 .. length {
			if block[i] == `\n` && i + 1 < length && block[i + 1] == 0x0b {
				adversarial++
				break
			}
		}
		for limit in [1, 3, 100] {
			assert_header_count(block, limit)
		}
	}
	assert adversarial > 1000, 'the fuzz generated only ${adversarial} blocks with a newline before a 0x0b'
}

fn test_a_small_block_cannot_exceed_the_count_limit() {
	// Every byte of the block can be a newline, so a block of n bytes holds at
	// most n lines; only a block no longer than the limit can skip the scan.
	assert headers_cannot_exceed(0, 1)
	assert headers_cannot_exceed(7, 7)
	assert headers_cannot_exceed(24, 24)
	assert !headers_cannot_exceed(24, 7)
	assert !headers_cannot_exceed(65_536, 100)
}

fn test_blank_header_lines_count_toward_the_limit() {
	state := &LimitState{}
	app := limit_app(state, Limits{
		max_header_count: 2
	})!
	r := app.serve(limit_request('/hit', '\n\n\n', ''))
	assert r.status == 431, 'expected 431 for three blank header lines, got ${r.status}'
	assert state.hits == 0, 'the chain must not run for a rejected header block'
}
