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
		r.get('/hit', fn (mut c Ctx) !Response {
			c.app[LimitState]().hit()
			return text('ok')
		})!
		r.get('/slow', fn (mut c Ctx) !Response {
			c.app[LimitState]().hit()
			time.sleep(50 * time.millisecond)
			return text('slow')
		})!
		r.get('/budget', fn (mut c Ctx) !Response {
			return text('${c.remaining() > 0}')
		})!
	})!
	return app
}

// upload_app builds an app whose routes declare their own body limits: `/small`
// keeps the application limit, `/upload` raises it, and the `/files` group raises
// it once for the routes inside.
fn upload_app(state &LimitState, app_limit i64) !&App {
	app := new(state)
	app.configure(
		limits: Limits{
			max_body_size: app_limit
		}
	)
	app.routes(fn (mut r Router) ! {
		r.post('/small', fn (mut c Ctx) !Response {
			c.app[LimitState]().hit()
			return text('small')
		})!
		r.post('/upload', fn (mut c Ctx) !Response {
			c.app[LimitState]().hit()
			return text('upload')
		}, max_body_size: 32)!
		r.group('/files', fn (mut g Group) ! {
			g.max_body_size(64)
			g.post('/upload', fn (mut c Ctx) !Response {
				c.app[LimitState]().hit()
				return text('group upload')
			})!
			g.post('/tiny', fn (mut c Ctx) !Response {
				c.app[LimitState]().hit()
				return text('tiny')
			}, max_body_size: 16)!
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
		body:    body.bytes()
	}
}

// limit_post builds the adapter-side POST request the upload routes answer.
fn limit_post(path string, body string) &RawRequest {
	return &RawRequest{
		method: 'POST'.bytes()
		path:   path.bytes()
		body:   body.bytes()
	}
}

// limit_text returns the text of a text body, or `''` for any other variant.
fn limit_text(r Response) string {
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
	assert got.request_timeout == default_request_timeout, 'expected the default ${default_request_timeout}, got ${got.request_timeout}'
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

fn test_a_route_limit_raises_the_application_limit() {
	state := &LimitState{}
	app := upload_app(state, 8)!
	body := '01234567890123456789' // 20 bytes, above the 8-byte application limit
	upload := app.serve(limit_post('/upload', body))
	assert upload.status == 200, 'expected 200 from the raised route, got ${upload.status}'
	small := app.serve(limit_post('/small', body))
	assert small.status == 413, 'expected 413 from the default route, got ${small.status}'
	assert state.hits == 1, 'only the accepted request must reach the chain'
}

fn test_a_group_limit_applies_and_a_route_limit_wins() {
	state := &LimitState{}
	app := upload_app(state, 8)!
	body := '01234567890123456789012345678901234567890123456789' // 50 bytes
	group := app.serve(limit_post('/files/upload', body))
	assert group.status == 200, 'expected the group limit to admit 50 bytes, got ${group.status}'
	tiny := app.serve(limit_post('/files/tiny', body))
	assert tiny.status == 413, 'expected the route limit to win over the group, got ${tiny.status}'
	assert state.hits == 1
}

fn test_check_body_size_answers_for_the_matched_route() {
	state := &LimitState{}
	app := upload_app(state, 8)!
	if err := app.check_body_size('POST'.bytes(), '/upload'.bytes(), 20) {
		assert false, 'expected the raised route to admit 20 bytes, got ${err.status}'
	}
	if err := app.check_body_size('POST'.bytes(), '/upload'.bytes(), 40) {
		assert err.status == 413, 'expected 413 above the route limit, got ${err.status}'
	} else {
		assert false, 'expected 413 above the route limit'
	}
	if err := app.check_body_size('POST'.bytes(), '/small'.bytes(), 20) {
		assert err.status == 413, 'expected 413 above the application limit, got ${err.status}'
	} else {
		assert false, 'expected 413 above the application limit'
	}
	// A path that matches nothing falls back to the application limit.
	if err := app.check_body_size('POST'.bytes(), '/missing'.bytes(), 20) {
		assert err.status == 413, 'expected the application limit on a miss, got ${err.status}'
	} else {
		assert false, 'expected the application limit on a miss'
	}
	// An unsupported method has no route either.
	if err := app.check_body_size('TRACE'.bytes(), '/upload'.bytes(), 20) {
		assert err.status == 413, 'expected the application limit for an unknown method, got ${err.status}'
	} else {
		assert false, 'expected the application limit for an unknown method'
	}
	assert state.hits == 0, 'the check must not run a handler'
}

fn test_a_missed_route_still_gets_the_application_body_limit() {
	state := &LimitState{}
	app := upload_app(state, 8)!
	r := app.serve(limit_request('/missing', '', 'more than eight bytes'))
	assert r.status == 413, 'expected 413 before a 404, got ${r.status}'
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
	assert served.expired, 'a served context must be marked expired'
	mut rejected := Ctx{}
	app.serve_into(mut rejected, limit_request('/hit', '', 'more than eight bytes'))
	assert rejected.expired, 'a rejected context must be marked expired'
	mut missing := Ctx{}
	app.serve_into(mut missing, limit_request('/missing', '', ''))
	assert missing.expired, 'a miss must be marked expired'
}

fn test_reset_clears_the_deadline() {
	mut c := Ctx{
		deadline: 1
	}
	assert c.timed_out(), 'a deadline in the past must read as timed out'
	assert c.remaining() == 0
	c.reset()
	assert c.deadline == 0, 'expected 0, got ${c.deadline}'
	assert !c.timed_out()
	assert c.remaining() == 0
}
